package dev.orbit.android.ui.sheets

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.ui.stage.SubagentInspectorTarget
import dev.orbit.android.ui.stage.resolveSessionSubagents
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.assignOrbitSubagentAvatars
import dev.orbit.android.ui.theme.orbitSubagentAvatarForSlug
import uniffi.orbit_ffi_uniffi.FfiSessionBackgroundTaskStatus
import uniffi.orbit_ffi_uniffi.FfiToolStatus

/**
 * Per-session Overview sheet aligned with Desktop `StageOverviewPanel` and iOS `SessionOverviewSheet`:
 * surfaces Session Summary, Subagents (with direct Inspector launch), Live Background Tasks,
 * Changed/Touched Files, and quick Workspace Tools.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SessionOverviewSheet(
    ui: OrbitUiState,
    onInspectSubagent: (SubagentInspectorTarget) -> Unit,
    onOpenDiffFile: (String?) -> Unit,
    onOpenFiles: () -> Unit,
    onOpenTerminal: () -> Unit,
    onOpenWorkspaceBoard: () -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val activeAgent = ui.activeAgent
    val subagents = remember(
        ui.selectedHostId,
        ui.selectedAgentId,
        ui.isNewSessionMode,
        ui.agentStage?.insights?.subagents,
        ui.hostDetail,
        ui.hostDetailsByHostId,
    ) {
        resolveSessionSubagents(ui)
    }
    val avatars = remember(subagents) {
        assignOrbitSubagentAvatars(subagents.map { it.childAgentId ?: it.providerSubagentId ?: it.id })
    }
    val backgroundTasks = ui.agentStage?.insights?.backgroundTasks.orEmpty()
    val touchedFiles = ui.agentStage?.insights?.touchedFiles.orEmpty()
    val diffFiles = ui.gitReview?.diffFiles?.takeIf { it.isNotEmpty() }
        ?: ui.agentStage?.sessionTurnDiffs.orEmpty()
    val diffAdd = diffFiles.sumOf { it.additions.toInt() }
    val diffDel = diffFiles.sumOf { it.deletions.toInt() }
    val terminalCount = ui.hostDetail?.terminals?.size ?: 0

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .fillMaxHeight(0.88f)
                .navigationBarsPadding()
                .padding(horizontal = OrbitSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.header_session_overview),
                    style = typography.title,
                    color = colors.fgPrimary,
                    modifier = Modifier.weight(1f),
                )
                Box(
                    modifier = Modifier
                        .size(44.dp)
                        .clip(CircleShape)
                        .background(colors.subtleFill, CircleShape)
                        .clickable(onClick = onDismiss),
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

            LazyColumn(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                contentPadding = PaddingValues(bottom = OrbitSpacing.xl),
            ) {
                if (activeAgent != null) {
                    item(key = "summary") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    OrbitProviderIcon(provider = activeAgent.provider, size = 15.dp)
                                    Text(
                                        text = if (activeAgent.isPersonalRouter) {
                                            stringResource(R.string.header_personal_agent)
                                        } else {
                                            activeAgent.title.ifBlank { activeAgent.providerLabel }
                                        },
                                        style = typography.subheadSemiBold,
                                        color = colors.fgPrimary,
                                        maxLines = 2,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f),
                                    )
                                }
                                activeAgent.taskSummary?.takeIf { it.isNotBlank() }?.let { summary ->
                                    Text(
                                        text = summary.trim(),
                                        style = typography.meta,
                                        color = colors.fgSecondary,
                                    )
                                }
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    Text(
                                        text = activeAgent.statusLabel.ifBlank { stringResource(R.string.subagent_status_idle) },
                                        style = typography.meta,
                                        color = colors.fgSecondary,
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(colors.subtleFill, CircleShape)
                                            .padding(horizontal = 8.dp, vertical = 2.dp),
                                    )
                                    val branch = activeAgent.worktreeBranch?.takeIf { it.isNotBlank() }
                                        ?: ui.gitReview?.branch?.takeIf { it.isNotBlank() }
                                    if (!branch.isNullOrBlank()) {
                                        Row(
                                            modifier = Modifier
                                                .clip(CircleShape)
                                                .background(colors.subtleFill, CircleShape)
                                                .padding(horizontal = 8.dp, vertical = 2.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                                        ) {
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.GitBranch,
                                                contentDescription = null,
                                                tint = colors.fgMuted,
                                                size = 10.dp,
                                            )
                                            Text(
                                                text = branch,
                                                style = typography.code,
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

                if (subagents.isNotEmpty()) {
                    item(key = "subagents") {
                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(
                                text = "${stringResource(R.string.wave1_shell_menu_subagents)} (${subagents.size})",
                                style = typography.metaMedium,
                                color = colors.fgMuted,
                                modifier = Modifier.padding(horizontal = 4.dp),
                            )
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(0.dp)) {
                                Column {
                                    subagents.forEachIndexed { idx, sub ->
                                        val seed = sub.childAgentId ?: sub.providerSubagentId ?: sub.id
                                        val dotColor = when {
                                            sub.isAwaitingPermission -> colors.warning
                                            sub.status == FfiToolStatus.RUNNING -> colors.directAdded
                                            sub.status == FfiToolStatus.FAILED || sub.status == FfiToolStatus.DENIED -> colors.dangerRemoved
                                            else -> null
                                        }
                                        val canInspect = !sub.childAgentId.isNullOrBlank() || !sub.providerSubagentId.isNullOrBlank()
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .clickable(enabled = canInspect && sub.hostId.isNotBlank()) {
                                                    onInspectSubagent(
                                                        SubagentInspectorTarget(
                                                            hostId = sub.hostId,
                                                            parentHostId = sub.parentHostId,
                                                            parentAgentId = sub.parentAgentId,
                                                            childAgentId = sub.childAgentId,
                                                            providerSubagentId = sub.providerSubagentId,
                                                            title = sub.role.ifBlank { seed },
                                                            fallbackPrompt = sub.promptPreview.takeIf { it.isNotBlank() },
                                                            avatarSlug = sub.avatarSlug,
                                                        ),
                                                    )
                                                }
                                                .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            OrbitSubagentAvatar(
                                                seed = seed,
                                                size = 24.dp,
                                                assetOverride = orbitSubagentAvatarForSlug(sub.avatarSlug) ?: avatars[seed],
                                                statusDotColor = dotColor,
                                            )
                                            Column(
                                                modifier = Modifier.weight(1f),
                                                verticalArrangement = Arrangement.spacedBy(1.dp),
                                            ) {
                                                Text(
                                                    text = sub.role.ifBlank { seed },
                                                    style = typography.subheadMedium,
                                                    color = colors.fgPrimary,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                                if (sub.promptPreview.isNotBlank()) {
                                                    Text(
                                                        text = sub.promptPreview.trim(),
                                                        style = typography.meta,
                                                        color = colors.fgMuted,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                    )
                                                }
                                            }
                                            OrbitLucideIcon(
                                                iconRes = OrbitLucideIcons.ChevronRight,
                                                contentDescription = null,
                                                tint = colors.fgMuted,
                                                size = 13.dp,
                                            )
                                        }
                                        if (idx < subagents.lastIndex) {
                                            HorizontalDivider(
                                                modifier = Modifier.padding(start = 48.dp),
                                                thickness = OrbitSpacing.hairline,
                                                color = colors.hairline,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if (backgroundTasks.isNotEmpty()) {
                    item(key = "bg_tasks") {
                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(
                                text = "${stringResource(R.string.header_background_tasks)} (${backgroundTasks.size})",
                                style = typography.metaMedium,
                                color = colors.fgMuted,
                                modifier = Modifier.padding(horizontal = 4.dp),
                            )
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(0.dp)) {
                                Column {
                                    backgroundTasks.forEachIndexed { idx, task ->
                                        val isRunning = task.status == FfiSessionBackgroundTaskStatus.RUNNING
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                        ) {
                                            Box(
                                                modifier = Modifier
                                                    .size(7.dp)
                                                    .clip(CircleShape)
                                                    .background(
                                                        when (task.status) {
                                                            FfiSessionBackgroundTaskStatus.RUNNING -> colors.directAdded
                                                            FfiSessionBackgroundTaskStatus.QUEUED -> colors.warning
                                                        },
                                                    ),
                                            )
                                            Column(modifier = Modifier.weight(1f)) {
                                                Text(
                                                    text = task.title.ifBlank { task.command.orEmpty() },
                                                    style = typography.subheadMedium,
                                                    color = colors.fgPrimary,
                                                    maxLines = 1,
                                                    overflow = TextOverflow.Ellipsis,
                                                )
                                                if (task.subtitle.isNotBlank()) {
                                                    Text(
                                                        text = task.subtitle,
                                                        style = typography.meta,
                                                        color = if (isRunning) colors.fgSecondary else colors.fgMuted,
                                                        maxLines = 1,
                                                        overflow = TextOverflow.Ellipsis,
                                                    )
                                                }
                                            }
                                        }
                                        if (idx < backgroundTasks.lastIndex) {
                                            HorizontalDivider(
                                                modifier = Modifier.padding(start = OrbitSpacing.md),
                                                thickness = OrbitSpacing.hairline,
                                                color = colors.hairline,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                item(key = "tools") {
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text(
                            text = stringResource(R.string.wave1_shell_menu_workspace_tools),
                            style = typography.metaMedium,
                            color = colors.fgMuted,
                            modifier = Modifier.padding(horizontal = 4.dp),
                        )
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(0.dp)) {
                            Column {
                                OverviewToolRow(
                                    iconRes = OrbitLucideIcons.FileDiff,
                                    title = stringResource(R.string.nav_diff_review),
                                    badge = if (diffFiles.isNotEmpty()) {
                                        if (diffAdd > 0 || diffDel > 0) {
                                            "${diffFiles.size} · +$diffAdd -$diffDel"
                                        } else {
                                            diffFiles.size.toString()
                                        }
                                    } else {
                                        null
                                    },
                                    onClick = { onOpenDiffFile(null) },
                                )
                                HorizontalDivider(
                                    modifier = Modifier.padding(start = 44.dp),
                                    thickness = OrbitSpacing.hairline,
                                    color = colors.hairline,
                                )
                                OverviewToolRow(
                                    iconRes = OrbitLucideIcons.FolderTree,
                                    title = stringResource(R.string.nav_files),
                                    badge = null,
                                    onClick = onOpenFiles,
                                )
                                HorizontalDivider(
                                    modifier = Modifier.padding(start = 44.dp),
                                    thickness = OrbitSpacing.hairline,
                                    color = colors.hairline,
                                )
                                OverviewToolRow(
                                    iconRes = OrbitLucideIcons.SquareTerminal,
                                    title = stringResource(R.string.nav_terminal),
                                    badge = if (terminalCount > 0) terminalCount.toString() else null,
                                    onClick = onOpenTerminal,
                                )
                                if (ui.activeWorkspaceId != null) {
                                    HorizontalDivider(
                                        modifier = Modifier.padding(start = 44.dp),
                                        thickness = OrbitSpacing.hairline,
                                        color = colors.hairline,
                                    )
                                    OverviewToolRow(
                                        iconRes = OrbitLucideIcons.Layers,
                                        title = stringResource(R.string.nav_workspace_board),
                                        badge = null,
                                        onClick = onOpenWorkspaceBoard,
                                    )
                                }
                            }
                        }
                    }
                }

                if (touchedFiles.isNotEmpty()) {
                    item(key = "touched_files") {
                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(
                                text = "${stringResource(R.string.header_touched_files)} (${touchedFiles.size})",
                                style = typography.metaMedium,
                                color = colors.fgMuted,
                                modifier = Modifier.padding(horizontal = 4.dp),
                            )
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(0.dp)) {
                                Column {
                                    touchedFiles.take(12).forEachIndexed { idx, file ->
                                        Row(
                                            modifier = Modifier
                                                .fillMaxWidth()
                                                .clickable { onOpenDiffFile(file.path) }
                                                .padding(horizontal = OrbitSpacing.md, vertical = 9.dp),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                                        ) {
                                            Text(
                                                text = file.displayPath.ifBlank { OrbitFormatters.shortPath(file.path) },
                                                style = typography.code,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                                modifier = Modifier.weight(1f),
                                            )
                                            if (file.additions > 0u) {
                                                Text(
                                                    text = "+${file.additions}",
                                                    style = typography.code,
                                                    color = colors.directAdded,
                                                )
                                            }
                                            if (file.deletions > 0u) {
                                                Text(
                                                    text = "-${file.deletions}",
                                                    style = typography.code,
                                                    color = colors.dangerRemoved,
                                                )
                                            }
                                        }
                                        if (idx < minOf(touchedFiles.size, 12) - 1) {
                                            HorizontalDivider(
                                                modifier = Modifier.padding(start = OrbitSpacing.md),
                                                thickness = OrbitSpacing.hairline,
                                                color = colors.hairline,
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
}

@Composable
private fun OverviewToolRow(
    iconRes: Int,
    title: String,
    badge: String?,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onClick)
            .padding(horizontal = OrbitSpacing.md, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        OrbitLucideIcon(
            iconRes = iconRes,
            contentDescription = null,
            tint = colors.fgSecondary,
            size = 16.dp,
        )
        Text(
            text = title,
            style = typography.subheadMedium,
            color = colors.fgPrimary,
            modifier = Modifier.weight(1f),
        )
        if (!badge.isNullOrBlank()) {
            Text(
                text = badge,
                style = typography.code,
                color = colors.fgMuted,
                modifier = Modifier
                    .clip(RoundedCornerShape(6.dp))
                    .background(colors.subtleFill)
                    .padding(horizontal = 6.dp, vertical = 2.dp),
            )
        }
        OrbitLucideIcon(
            iconRes = OrbitLucideIcons.ChevronRight,
            contentDescription = null,
            tint = colors.fgMuted,
            size = 13.dp,
        )
    }
}
