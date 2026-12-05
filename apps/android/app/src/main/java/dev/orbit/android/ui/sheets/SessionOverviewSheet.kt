package dev.orbit.android.ui.sheets

import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.stage.SubagentInspectorTarget
import dev.orbit.android.ui.stage.resolveSessionSubagents
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitProviderIcon
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.assignOrbitSubagentAvatars
import dev.orbit.android.ui.theme.orbitSubagentAvatarForSlug
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import uniffi.orbit_ffi_uniffi.FfiSessionBackgroundTaskStatus
import uniffi.orbit_ffi_uniffi.FfiToolStatus

internal const val ORBIT_TOOL_SHEET_HEIGHT_FRACTION: Float = 0.90f
internal val ORBIT_TOOL_SHEET_CARD_RADIUS: Dp = 14.dp

/**
 * Generates collision-safe, non-index-coupled keys for virtualized [LazyColumn] items.
 * Distinct base keys stay verbatim across insertions/reorders; duplicate payloads receive
 * a deterministic `#n` suffix so Compose never throws on duplicate keys.
 */
internal fun <T> assignStableUniqueKeys(
    items: List<T>,
    baseKey: (T) -> String,
): List<String> {
    if (items.isEmpty()) return emptyList()
    val counts = HashMap<String, Int>(items.size)
    return items.map { item ->
        val raw = baseKey(item)
        val seen = counts[raw] ?: 0
        counts[raw] = seen + 1
        if (seen == 0) raw else "$raw#$seen"
    }
}

/**
 * Native Material 3 circular tonal icon button (`40.dp` visual container centered inside a full
 * `48.dp` M3 touch target) shared across tool modal sheets so adjacent controls never overlap.
 */
@Composable
internal fun OrbitToolSheetIconButton(
    @DrawableRes iconRes: Int,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    active: Boolean = false,
    tint: Color = OrbitTheme.colors.fgSecondary,
    iconSize: Dp = OrbitSpacing.iconSm,
) {
    val colors = OrbitTheme.colors
    FilledTonalIconButton(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier,
        shape = CircleShape,
        colors = IconButtonDefaults.filledTonalIconButtonColors(
            containerColor = if (active) colors.tonalContainerHigh else colors.tonalContainer,
            contentColor = if (active) colors.fgPrimary else tint,
            disabledContainerColor = colors.tonalContainer.copy(alpha = 0.5f),
            disabledContentColor = colors.fgMuted.copy(alpha = 0.45f),
        ),
    ) {
        OrbitLucideIcon(
            iconRes = iconRes,
            contentDescription = contentDescription,
            size = iconSize,
        )
    }
}

/**
 * Shared single-bar modal sheet header with symmetric vertical padding, semantic heading,
 * optional compact subtitle, `40.dp`/`48.dp` M3 tonal actions, and a full-width hairline divider.
 */
@Composable
internal fun OrbitToolSheetHeader(
    title: String,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
    subtitle: String? = null,
    subtitleIsCode: Boolean = false,
    subtitleOverflow: TextOverflow = TextOverflow.MiddleEllipsis,
    @DrawableRes leadingIconRes: Int? = null,
    closeEnabled: Boolean = true,
    actions: @Composable RowScope.() -> Unit = {},
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val cleanSubtitle = subtitle?.trim()?.takeIf { it.isNotEmpty() }

    Column(modifier = modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.md,
                    top = OrbitSpacing.xs,
                    bottom = OrbitSpacing.xs,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            if (leadingIconRes != null) {
                OrbitLucideIcon(
                    iconRes = leadingIconRes,
                    contentDescription = null,
                    tint = colors.fgPrimary,
                    size = OrbitSpacing.iconMd,
                )
            }
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                Text(
                    text = title,
                    style = typography.title,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.semantics { heading() },
                )
                if (cleanSubtitle != null) {
                    Text(
                        text = cleanSubtitle,
                        style = if (subtitleIsCode) {
                            typography.code.copy(fontFeatureSettings = "tnum")
                        } else {
                            typography.meta.copy(fontFeatureSettings = "tnum")
                        },
                        color = colors.fgMuted,
                        maxLines = 1,
                        overflow = subtitleOverflow,
                    )
                }
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                actions()
                OrbitToolSheetIconButton(
                    iconRes = OrbitLucideIcons.X,
                    contentDescription = stringResource(R.string.nav_close),
                    enabled = closeEnabled,
                    onClick = {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onClose()
                    },
                )
            }
        }
        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
    }
}

/**
 * Strictly non-interactive section header for grouped inset cards (zero ripple/click target,
 * semantic heading, tabular numerals for trailing counts).
 */
@Composable
internal fun OrbitToolSheetSectionHeader(
    title: String,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Text(
        text = title,
        style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
        color = colors.fgMuted,
        maxLines = 1,
        overflow = TextOverflow.Ellipsis,
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitSpacing.xs)
            .semantics { heading() },
    )
}

/**
 * Single virtualized row slice of an [OrbitGroupedInsetCard] for use inside a `LazyColumn`
 * with `verticalArrangement = Arrangement.Top`. Draws seamless outer hairline corners without
 * double horizontal borders between adjacent items and places an inset divider between rows.
 */
@Composable
internal fun OrbitToolSheetGroupedSlice(
    index: Int,
    count: Int,
    modifier: Modifier = Modifier,
    dividerStartInset: Dp = OrbitSpacing.md,
    showDivider: Boolean = index < count - 1,
    cornerRadius: Dp = ORBIT_TOOL_SHEET_CARD_RADIUS,
    content: @Composable () -> Unit,
) {
    val colors = OrbitTheme.colors
    val borderColor = colors.hairline
    val shape = when {
        count <= 1 -> RoundedCornerShape(cornerRadius)
        index == 0 -> RoundedCornerShape(topStart = cornerRadius, topEnd = cornerRadius)
        index == count - 1 -> RoundedCornerShape(bottomStart = cornerRadius, bottomEnd = cornerRadius)
        else -> RectangleShape
    }

    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.elevated, shape)
            .then(
                if (count <= 1) {
                    Modifier.border(OrbitSpacing.hairline, borderColor, shape)
                } else {
                    Modifier.drawWithContent {
                        drawContent()
                        val strokePx = OrbitSpacing.hairline.toPx().coerceAtLeast(0.5f)
                        val half = strokePx / 2f
                        val radiusPx = (cornerRadius.toPx() - half).coerceAtLeast(0f)
                        when {
                            index == 0 -> {
                                clipRect(left = 0f, top = 0f, right = size.width, bottom = size.height) {
                                    drawRoundRect(
                                        color = borderColor,
                                        topLeft = Offset(half, half),
                                        size = Size(
                                            width = (size.width - strokePx).coerceAtLeast(0f),
                                            height = size.height + radiusPx,
                                        ),
                                        cornerRadius = CornerRadius(radiusPx, radiusPx),
                                        style = Stroke(width = strokePx),
                                    )
                                }
                            }
                            index == count - 1 -> {
                                clipRect(left = 0f, top = 0f, right = size.width, bottom = size.height) {
                                    drawRoundRect(
                                        color = borderColor,
                                        topLeft = Offset(half, -radiusPx),
                                        size = Size(
                                            width = (size.width - strokePx).coerceAtLeast(0f),
                                            height = (size.height + radiusPx - half).coerceAtLeast(0f),
                                        ),
                                        cornerRadius = CornerRadius(radiusPx, radiusPx),
                                        style = Stroke(width = strokePx),
                                    )
                                }
                            }
                            else -> {
                                drawLine(
                                    color = borderColor,
                                    start = Offset(half, 0f),
                                    end = Offset(half, size.height),
                                    strokeWidth = strokePx,
                                )
                                drawLine(
                                    color = borderColor,
                                    start = Offset(size.width - half, 0f),
                                    end = Offset(size.width - half, size.height),
                                    strokeWidth = strokePx,
                                )
                            }
                        }
                    }
                },
            ),
    ) {
        content()
        if (showDivider) {
            HorizontalDivider(
                modifier = Modifier.padding(start = dividerStartInset),
                thickness = OrbitSpacing.hairline,
                color = colors.hairline,
            )
        }
    }
}

/**
 * Per-session Overview sheet aligned with Desktop `StageOverviewPanel` and iOS `SessionOverviewSheet`:
 * surfaces Session Summary, Subagents (with direct Inspector launch), Live Background Tasks,
 * Changed/Touched Files, and quick Workspace Tools.
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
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
    val haptics = rememberOrbitHaptics()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val activeAgent = ui.activeAgent
    val compactHostLabel = remember(ui.selectedHost, ui.hosts) {
        val host = ui.selectedHost ?: return@remember null
        if (ui.hosts.size <= 1) null else formatCompactHostCardLabel(host, ui.hosts).takeIf { it.isNotBlank() }
    }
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
    val subagentKeys = remember(subagents) {
        assignStableUniqueKeys(subagents) { sub ->
            val seed = sub.childAgentId ?: sub.providerSubagentId ?: sub.id
            "subagent:${sub.hostId}:$seed"
        }
    }
    val avatars = remember(subagents) {
        assignOrbitSubagentAvatars(subagents.map { it.childAgentId ?: it.providerSubagentId ?: it.id })
    }
    val backgroundTasks = ui.agentStage?.insights?.backgroundTasks.orEmpty()
    val backgroundTaskKeys = remember(backgroundTasks) {
        assignStableUniqueKeys(backgroundTasks) { task -> "bg_task:${task.id}" }
    }
    val touchedFiles = ui.agentStage?.insights?.touchedFiles.orEmpty()
    val visibleTouchedFiles = remember(touchedFiles) { touchedFiles.take(12) }
    val touchedFileKeys = remember(visibleTouchedFiles) {
        assignStableUniqueKeys(visibleTouchedFiles) { file -> "touched:${file.path}" }
    }
    val diffFiles = remember(ui.gitReview?.diffFiles, ui.agentStage?.sessionTurnDiffs) {
        ui.gitReview?.diffFiles?.takeIf { it.isNotEmpty() }
            ?: ui.agentStage?.sessionTurnDiffs.orEmpty()
    }
    val diffStats = remember(diffFiles) {
        diffFiles.sumOf { it.additions.toInt() } to diffFiles.sumOf { it.deletions.toInt() }
    }
    val diffAdd = diffStats.first
    val diffDel = diffStats.second
    val terminalCount = ui.hostDetail?.terminals?.size ?: 0
    val hasPriorContentBeforeSubagents = activeAgent != null
    val hasPriorContentBeforeBgTasks = hasPriorContentBeforeSubagents || subagents.isNotEmpty()
    val hasPriorContentBeforeTools = hasPriorContentBeforeBgTasks || backgroundTasks.isNotEmpty()

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
        contentWindowInsets = { WindowInsets(0, 0, 0, 0) },
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .imePadding()
                .fillMaxHeight(ORBIT_TOOL_SHEET_HEIGHT_FRACTION),
        ) {
            OrbitToolSheetHeader(
                title = stringResource(R.string.header_session_overview),
                subtitle = compactHostLabel,
                subtitleOverflow = TextOverflow.MiddleEllipsis,
                onClose = onDismiss,
            )

            LazyColumn(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxWidth(),
                verticalArrangement = Arrangement.Top,
                contentPadding = PaddingValues(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = OrbitSpacing.md,
                    bottom = OrbitSpacing.xl,
                ),
            ) {
                if (activeAgent != null) {
                    item(key = "summary", contentType = "summary") {
                        OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.md)) {
                            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                Row(
                                    verticalAlignment = Alignment.Top,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    OrbitProviderIcon(
                                        provider = activeAgent.provider,
                                        size = 15.dp,
                                        modifier = Modifier.padding(top = 2.dp),
                                    )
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
                                FlowRow(
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    verticalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    Text(
                                        text = activeAgent.statusLabel.ifBlank { stringResource(R.string.subagent_status_idle) },
                                        style = typography.meta,
                                        color = colors.fgSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier
                                            .clip(CircleShape)
                                            .background(colors.subtleFill, CircleShape)
                                            .padding(horizontal = 8.dp, vertical = 3.dp),
                                    )
                                    val branch = activeAgent.worktreeBranch?.takeIf { it.isNotBlank() }
                                        ?: ui.gitReview?.branch?.takeIf { it.isNotBlank() }
                                    if (!branch.isNullOrBlank()) {
                                        Row(
                                            modifier = Modifier
                                                .clip(CircleShape)
                                                .background(colors.subtleFill, CircleShape)
                                                .padding(horizontal = 8.dp, vertical = 3.dp),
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
                                                overflow = TextOverflow.MiddleEllipsis,
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if (subagents.isNotEmpty()) {
                    item(key = "subagents_header", contentType = "section_header") {
                        OrbitToolSheetSectionHeader(
                            title = "${stringResource(R.string.wave1_shell_menu_subagents)} (${subagents.size})",
                            modifier = Modifier.padding(
                                top = if (hasPriorContentBeforeSubagents) OrbitSpacing.md else 0.dp,
                                bottom = 6.dp,
                            ),
                        )
                    }
                    itemsIndexed(
                        items = subagents,
                        key = { idx, _ -> subagentKeys[idx] },
                        contentType = { _, _ -> "subagent_row" },
                    ) { idx, sub ->
                        val seed = sub.childAgentId ?: sub.providerSubagentId ?: sub.id
                        val dotColor = when {
                            sub.isAwaitingPermission -> colors.warning
                            sub.status == FfiToolStatus.RUNNING -> colors.directAdded
                            sub.status == FfiToolStatus.FAILED || sub.status == FfiToolStatus.DENIED -> colors.dangerRemoved
                            else -> null
                        }
                        val canInspect = (!sub.childAgentId.isNullOrBlank() || !sub.providerSubagentId.isNullOrBlank()) &&
                            sub.hostId.isNotBlank()

                        // 12.dp start padding + 24.dp avatar + 8.dp spacing = 44.dp
                        OrbitToolSheetGroupedSlice(
                            index = idx,
                            count = subagents.size,
                            dividerStartInset = 44.dp,
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .then(
                                        if (canInspect) {
                                            Modifier.clickable(role = Role.Button) {
                                                haptics.perform(OrbitHapticTier.SELECTION)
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
                                        } else {
                                            Modifier
                                        },
                                    )
                                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                OrbitSubagentAvatar(
                                    seed = seed,
                                    size = 24.dp,
                                    assetOverride = orbitSubagentAvatarForSlug(sub.avatarSlug) ?: avatars[seed],
                                    statusDotColor = dotColor,
                                    modifier = Modifier.clearAndSetSemantics {},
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
                                if (canInspect) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.ChevronRight,
                                        contentDescription = null,
                                        tint = colors.fgMuted,
                                        size = 13.dp,
                                    )
                                }
                            }
                        }
                    }
                }

                if (backgroundTasks.isNotEmpty()) {
                    item(key = "bg_tasks_header", contentType = "section_header") {
                        OrbitToolSheetSectionHeader(
                            title = "${stringResource(R.string.header_background_tasks)} (${backgroundTasks.size})",
                            modifier = Modifier.padding(
                                top = if (hasPriorContentBeforeBgTasks) OrbitSpacing.md else 0.dp,
                                bottom = 6.dp,
                            ),
                        )
                    }
                    itemsIndexed(
                        items = backgroundTasks,
                        key = { idx, _ -> backgroundTaskKeys[idx] },
                        contentType = { _, _ -> "bg_task_row" },
                    ) { idx, task ->
                        val isRunning = task.status == FfiSessionBackgroundTaskStatus.RUNNING
                        // 12.dp start padding + 7.dp status dot + 8.dp spacing = 27.dp
                        OrbitToolSheetGroupedSlice(
                            index = idx,
                            count = backgroundTasks.size,
                            dividerStartInset = 27.dp,
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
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
                                Column(
                                    modifier = Modifier.weight(1f),
                                    verticalArrangement = Arrangement.spacedBy(1.dp),
                                ) {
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
                                            style = typography.meta.copy(fontFeatureSettings = "tnum"),
                                            color = if (isRunning) colors.fgSecondary else colors.fgMuted,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                item(key = "tools_header", contentType = "section_header") {
                    OrbitToolSheetSectionHeader(
                        title = stringResource(R.string.wave1_shell_menu_workspace_tools),
                        modifier = Modifier.padding(
                            top = if (hasPriorContentBeforeTools) OrbitSpacing.md else 0.dp,
                            bottom = 6.dp,
                        ),
                    )
                }
                item(key = "tools_card", contentType = "tools_card") {
                    // 12.dp start padding + 16.dp icon + 8.dp spacing = 36.dp
                    val toolDividerInset = 36.dp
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
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    onOpenDiffFile(null)
                                },
                            )
                            HorizontalDivider(
                                modifier = Modifier.padding(start = toolDividerInset),
                                thickness = OrbitSpacing.hairline,
                                color = colors.hairline,
                            )
                            OverviewToolRow(
                                iconRes = OrbitLucideIcons.FolderTree,
                                title = stringResource(R.string.nav_files),
                                badge = null,
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    onOpenFiles()
                                },
                            )
                            HorizontalDivider(
                                modifier = Modifier.padding(start = toolDividerInset),
                                thickness = OrbitSpacing.hairline,
                                color = colors.hairline,
                            )
                            OverviewToolRow(
                                iconRes = OrbitLucideIcons.SquareTerminal,
                                title = stringResource(R.string.nav_terminal),
                                badge = if (terminalCount > 0) terminalCount.toString() else null,
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    onOpenTerminal()
                                },
                            )
                            if (ui.activeWorkspaceId != null) {
                                HorizontalDivider(
                                    modifier = Modifier.padding(start = toolDividerInset),
                                    thickness = OrbitSpacing.hairline,
                                    color = colors.hairline,
                                )
                                OverviewToolRow(
                                    iconRes = OrbitLucideIcons.Layers,
                                    title = stringResource(R.string.nav_workspace_board),
                                    badge = null,
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        onOpenWorkspaceBoard()
                                    },
                                )
                            }
                        }
                    }
                }

                if (visibleTouchedFiles.isNotEmpty()) {
                    item(key = "touched_files_header", contentType = "section_header") {
                        OrbitToolSheetSectionHeader(
                            title = "${stringResource(R.string.header_touched_files)} (${touchedFiles.size})",
                            modifier = Modifier.padding(top = OrbitSpacing.md, bottom = 6.dp),
                        )
                    }
                    itemsIndexed(
                        items = visibleTouchedFiles,
                        key = { idx, _ -> touchedFileKeys[idx] },
                        contentType = { _, _ -> "touched_file_row" },
                    ) { idx, file ->
                        OrbitToolSheetGroupedSlice(
                            index = idx,
                            count = visibleTouchedFiles.size,
                            dividerStartInset = OrbitSpacing.md,
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .clickable(role = Role.Button) {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        onOpenDiffFile(file.path)
                                    }
                                    .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Text(
                                    text = file.displayPath.ifBlank { OrbitFormatters.shortPath(file.path) },
                                    style = typography.code,
                                    color = colors.fgPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.MiddleEllipsis,
                                    modifier = Modifier.weight(1f),
                                )
                                if (file.additions > 0u) {
                                    Text(
                                        text = "+${file.additions}",
                                        style = typography.code.copy(fontFeatureSettings = "tnum"),
                                        color = colors.directAdded,
                                        maxLines = 1,
                                    )
                                }
                                if (file.deletions > 0u) {
                                    Text(
                                        text = "-${file.deletions}",
                                        style = typography.code.copy(fontFeatureSettings = "tnum"),
                                        color = colors.dangerRemoved,
                                        maxLines = 1,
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

@Composable
private fun OverviewToolRow(
    @DrawableRes iconRes: Int,
    title: String,
    badge: String?,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = OrbitSpacing.touchTarget)
            .clickable(role = Role.Button, onClick = onClick)
            .padding(horizontal = OrbitSpacing.md, vertical = 11.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        OrbitLucideIcon(
            iconRes = iconRes,
            contentDescription = null,
            tint = colors.fgSecondary,
            size = OrbitSpacing.iconSm,
        )
        Text(
            text = title,
            style = typography.subheadMedium,
            color = colors.fgPrimary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        if (!badge.isNullOrBlank()) {
            Text(
                text = badge,
                style = typography.code.copy(fontFeatureSettings = "tnum"),
                color = colors.fgMuted,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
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
