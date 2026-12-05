package dev.orbit.android.ui.stage

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.SizeTransform
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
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
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitSubagentAvatar
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.orbitHorizontalScrollDrawerArbitration
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import dev.orbit.android.ui.theme.rememberReducedMotion
import java.util.Locale
import kotlinx.coroutines.delay
import uniffi.orbit_ffi_uniffi.FfiQuestionItem
import uniffi.orbit_ffi_uniffi.FfiTimelineItem
import uniffi.orbit_ffi_uniffi.FfiToolCallDetail

private val DEFAULT_PERMISSION_DECISIONS: List<String> = listOf("allow", "allow_session", "deny")
private const val DECISION_SUBMIT_RESET_MS: Long = 4_000L
private val DECISION_BUTTON_CONTENT_PADDING = PaddingValues(horizontal = OrbitSpacing.md, vertical = 10.dp)
private val DECISION_OPTION_VERTICAL_PADDING = 10.dp
private val DECISION_INDICATOR_SIZE = 18.dp
private val DECISION_RADIO_DOT_SIZE = 8.dp
private val DECISION_CHECK_ICON_SIZE = 12.dp

private sealed interface QueuedDecisionItem {
    val seq: ULong
    val requestId: String

    data class Permission(val item: FfiTimelineItem.PermissionRequest) : QueuedDecisionItem {
        override val seq: ULong = item.seq
        override val requestId: String = item.requestId
    }

    data class Question(val item: FfiTimelineItem.QuestionRequest) : QueuedDecisionItem {
        override val seq: ULong = item.seq
        override val requestId: String = item.requestId
    }
}

private fun isDenyDecision(raw: String): Boolean =
    raw.contains("deny", ignoreCase = true) ||
        raw.contains("reject", ignoreCase = true) ||
        raw.contains("cancel", ignoreCase = true)

private fun isSessionDecision(raw: String): Boolean =
    raw.contains("session", ignoreCase = true) ||
        raw.contains("always", ignoreCase = true)

/**
 * Unclipped Single-Focus Decision Queue (`H-20`):
 * - Combines pending permissions and pending questions into a unified `seq`-sorted queue
 *   and renders ONLY ONE active card at a time at its natural unclipped height (with a
 *   viewport-aware vertical scroll cap on long/high-font-scale questions), plus a compact
 *   tabular `1 / N` + `<` `>` stepper when `N > 1`.
 * - Immediate awaiting-permission override: any subagent awaiting approval surfaces immediately
 *   with its deterministic `OrbitSubagentAvatar` even while the foreground parent agent is running.
 */
@Composable
fun StickyDecisionBar(
    pendingPermissions: List<FfiTimelineItem>,
    pendingQuestions: List<FfiTimelineItem>,
    onResolvePermission: (requestId: String, decision: String) -> Unit,
    onAnswerQuestion: (requestId: String, answers: List<List<String>>) -> Unit,
    modifier: Modifier = Modifier,
    awaitingSubagents: List<ScopedChildSubagent> = emptyList(),
    onOpenSubagent: ((ScopedChildSubagent) -> Unit)? = null,
    isForegroundRunning: Boolean = false,
) {
    val queue = remember(pendingPermissions, pendingQuestions) {
        buildList {
            pendingPermissions
                .filterIsInstance<FfiTimelineItem.PermissionRequest>()
                .filter { it.resolvedDecision == null }
                .forEach { add(QueuedDecisionItem.Permission(it)) }

            pendingQuestions
                .filterIsInstance<FfiTimelineItem.QuestionRequest>()
                .filter { it.resolvedAnswers == null }
                .forEach { add(QueuedDecisionItem.Question(it)) }
        }
            .distinctBy { it.requestId }
            .sortedBy { it.seq }
    }

    val effectiveAwaitingSubagents = remember(awaitingSubagents, isForegroundRunning) {
        awaitingSubagents.filter { it.agent.isAwaitingPermission && it.agent.archivedAtRfc3339 == null }
    }

    if (queue.isEmpty() && effectiveAwaitingSubagents.isEmpty()) return

    val reducedMotion = rememberReducedMotion()
    val isRtl = LocalLayoutDirection.current == LayoutDirection.Rtl

    Column(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xs),
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        // Immediate awaiting-permission subagent override (bypasses foreground suppression!)
        if (effectiveAwaitingSubagents.isNotEmpty() && onOpenSubagent != null) {
            AwaitingSubagentsStrip(
                subagents = effectiveAwaitingSubagents,
                onOpenSubagent = onOpenSubagent,
            )
        }

        if (queue.isNotEmpty()) {
            var focusedRequestId by rememberSaveable { mutableStateOf<String?>(null) }
            var fallbackSlotIndex by rememberSaveable { mutableIntStateOf(0) }
            var stepDirection by remember { mutableIntStateOf(0) }

            val activeIndex = remember(queue, focusedRequestId, fallbackSlotIndex) {
                val byId = focusedRequestId?.let { targetId ->
                    queue.indexOfFirst { it.requestId == targetId }
                } ?: -1
                if (byId >= 0) {
                    byId
                } else {
                    fallbackSlotIndex.coerceIn(0, queue.lastIndex)
                }
            }

            val activeEntry = queue[activeIndex]
            LaunchedEffect(activeEntry.requestId, activeIndex) {
                if (focusedRequestId != activeEntry.requestId) {
                    focusedRequestId = activeEntry.requestId
                }
                if (fallbackSlotIndex != activeIndex) {
                    fallbackSlotIndex = activeIndex
                }
                stepDirection = 0
            }

            val onStepPrev: () -> Unit = {
                if (activeIndex > 0) {
                    val prevIdx = activeIndex - 1
                    stepDirection = -1
                    fallbackSlotIndex = prevIdx
                    focusedRequestId = queue[prevIdx].requestId
                }
            }
            val onStepNext: () -> Unit = {
                if (activeIndex < queue.lastIndex) {
                    val nextIdx = activeIndex + 1
                    stepDirection = 1
                    fallbackSlotIndex = nextIdx
                    focusedRequestId = queue[nextIdx].requestId
                }
            }

            AnimatedContent(
                targetState = activeEntry,
                contentKey = { it.requestId },
                transitionSpec = {
                    val transform = if (reducedMotion || stepDirection == 0) {
                        fadeIn(OrbitMotion.uiSpec<Float>(reducedMotion)) togetherWith
                            fadeOut(OrbitMotion.exitSpec<Float>(reducedMotion))
                    } else {
                        val visualDir = if (isRtl) -stepDirection else stepDirection
                        (fadeIn(OrbitMotion.uiSpec<Float>(reducedMotion)) +
                            slideInHorizontally(OrbitMotion.uiSpec<IntOffset>(reducedMotion)) { width ->
                                (width / 14) * visualDir
                            }) togetherWith
                            (fadeOut(OrbitMotion.exitSpec<Float>(reducedMotion)) +
                                slideOutHorizontally(OrbitMotion.exitSpec<IntOffset>(reducedMotion)) { width ->
                                    -(width / 14) * visualDir
                                })
                    }
                    transform using SizeTransform(
                        clip = false,
                        sizeAnimationSpec = { _, _ -> OrbitMotion.panelSpec<IntSize>(reducedMotion) },
                    )
                },
                label = "sticky_decision_queue_card",
            ) { entry ->
                val entryIndex = queue.indexOfFirst { it.requestId == entry.requestId }
                    .takeIf { it >= 0 }
                    ?: activeIndex
                when (entry) {
                    is QueuedDecisionItem.Permission -> {
                        PermissionDecisionCard(
                            permission = entry.item,
                            activeIndex = entryIndex,
                            totalCount = queue.size,
                            onStepPrev = onStepPrev,
                            onStepNext = onStepNext,
                            onResolve = onResolvePermission,
                        )
                    }
                    is QueuedDecisionItem.Question -> {
                        QuestionDecisionCard(
                            request = entry.item,
                            activeIndex = entryIndex,
                            totalCount = queue.size,
                            onStepPrev = onStepPrev,
                            onStepNext = onStepNext,
                            onSubmit = onAnswerQuestion,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun AwaitingSubagentsStrip(
    subagents: List<ScopedChildSubagent>,
    onOpenSubagent: (ScopedChildSubagent) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val first = subagents.first()
    val firstAgent = first.agent
    val shape = RoundedCornerShape(OrbitRadius.lg)

    Surface(
        shape = shape,
        color = colors.elevated,
        tonalElevation = 0.dp,
        shadowElevation = if (colors.isDark) 1.dp else 2.dp,
        border = BorderStroke(1.dp, colors.borderDefault),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = OrbitSpacing.touchTarget)
                .semantics(mergeDescendants = true) {}
                .clickable(role = Role.Button) {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onOpenSubagent(first)
                }
                .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            OrbitSubagentAvatar(
                seed = firstAgent.agentId,
                size = 24.dp,
                statusDotColor = colors.warning,
                modifier = Modifier.clearAndSetSemantics {},
            )
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = if (subagents.size == 1) {
                        firstAgent.title.ifBlank { firstAgent.providerLabel }
                    } else {
                        stringResource(R.string.stage_w1_activity_awaiting_subagents, subagents.size)
                    },
                    style = typography.subheadSemiBold.copy(fontFeatureSettings = "tnum"),
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = stringResource(R.string.stage_w1_subagent_needs_approval),
                    style = typography.meta,
                    color = colors.warning,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.ChevronRight,
                contentDescription = null,
                tint = colors.fgSecondary,
                size = OrbitSpacing.iconSm,
            )
        }
    }
}

@Composable
private fun DecisionQueueStepperPill(
    activeIndex: Int,
    totalCount: Int,
    accentColor: Color,
    onStepPrev: () -> Unit,
    onStepNext: () -> Unit,
) {
    if (totalCount <= 1) return

    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val pillShape = RoundedCornerShape(OrbitRadius.md)
    val canPrev = activeIndex > 0
    val canNext = activeIndex < totalCount - 1
    val buttonColors = IconButtonDefaults.iconButtonColors(
        contentColor = colors.fgPrimary,
        disabledContentColor = colors.fgMuted.copy(alpha = 0.45f),
    )

    Surface(
        shape = pillShape,
        color = colors.subtleFill,
        tonalElevation = 0.dp,
        border = BorderStroke(OrbitSpacing.hairline, colors.borderDefault),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconButton(
                onClick = {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onStepPrev()
                },
                enabled = canPrev,
                colors = buttonColors,
                modifier = Modifier.size(OrbitSpacing.touchTarget),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronLeft,
                    contentDescription = "Previous decision",
                    size = OrbitSpacing.iconSm,
                )
            }
            Text(
                text = stringResource(R.string.stage_w1_gallery_counter, activeIndex + 1, totalCount),
                style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                color = accentColor,
                maxLines = 1,
                softWrap = false,
                modifier = Modifier.semantics {
                    liveRegion = LiveRegionMode.Polite
                },
            )
            IconButton(
                onClick = {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onStepNext()
                },
                enabled = canNext,
                colors = buttonColors,
                modifier = Modifier.size(OrbitSpacing.touchTarget),
            ) {
                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronRight,
                    contentDescription = "Next decision",
                    size = OrbitSpacing.iconSm,
                )
            }
        }
    }
}

private fun permissionSemanticIcon(detail: FfiToolCallDetail): Int = when (detail) {
    is FfiToolCallDetail.Shell -> OrbitLucideIcons.Terminal
    is FfiToolCallDetail.FileEdit -> OrbitLucideIcons.FilePenLine
    is FfiToolCallDetail.FileRead -> OrbitLucideIcons.FileText
    is FfiToolCallDetail.Search -> OrbitLucideIcons.Search
    is FfiToolCallDetail.Subagent -> OrbitLucideIcons.Bot
    is FfiToolCallDetail.Generic -> OrbitLucideIcons.ShieldAlert
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun PermissionDecisionCard(
    permission: FfiTimelineItem.PermissionRequest,
    activeIndex: Int,
    totalCount: Int,
    onStepPrev: () -> Unit,
    onStepNext: () -> Unit,
    onResolve: (requestId: String, decision: String) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val cardShape = RoundedCornerShape(OrbitRadius.composer)
    val innerShape = RoundedCornerShape(OrbitRadius.md)
    var commandExpanded by remember(permission.requestId) { mutableStateOf(false) }
    var submittedDecision by remember(permission.requestId) { mutableStateOf<String?>(null) }
    val isSubmitting = submittedDecision != null

    // Stale-lock safety: recover buttons if a network drop leaves the card unresolved.
    LaunchedEffect(permission.requestId, submittedDecision) {
        if (submittedDecision != null) {
            delay(DECISION_SUBMIT_RESET_MS)
            submittedDecision = null
        }
    }

    val decisions = permission.allowedDecisions.ifEmpty { DEFAULT_PERMISSION_DECISIONS }
    val primaryDecisionIndex = remember(decisions) {
        decisions.indexOfFirst { raw ->
            when (raw.lowercase(Locale.ROOT)) {
                "allow", "allow_once", "approve", "once" -> true
                else -> false
            }
        }.takeIf { it >= 0 }
            ?: decisions.indexOfFirst { !isDenyDecision(it) && !isSessionDecision(it) }
                .takeIf { it >= 0 }
            ?: decisions.indexOfFirst { !isDenyDecision(it) }
    }

    Surface(
        shape = cardShape,
        color = colors.elevated,
        tonalElevation = 0.dp,
        shadowElevation = if (colors.isDark) 3.dp else 4.dp,
        border = BorderStroke(1.dp, colors.borderDefault),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(OrbitSpacing.md),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Row(
                    modifier = Modifier.weight(1f),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    OrbitLucideIcon(
                        iconRes = permissionSemanticIcon(permission.detail),
                        contentDescription = null,
                        tint = colors.warning,
                        size = OrbitSpacing.iconSm,
                    )
                    Text(
                        text = permission.title.ifBlank {
                            stringResource(R.string.stage_w1_subagent_needs_approval)
                        },
                        style = typography.subheadSemiBold,
                        color = colors.fgPrimary,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                DecisionQueueStepperPill(
                    activeIndex = activeIndex,
                    totalCount = totalCount,
                    accentColor = colors.warning,
                    onStepPrev = onStepPrev,
                    onStepNext = onStepNext,
                )
            }

            if (permission.commandOrPath.isNotBlank()) {
                val horizontalScrollState = key(permission.requestId) { rememberScrollState() }
                val expandedVerticalScrollState = key(permission.requestId) { rememberScrollState() }
                val toggleLabel = stringResource(
                    if (commandExpanded) R.string.stage_w1_show_less else R.string.stage_w1_show_more,
                )
                val arbitrationModifier = if (commandExpanded) {
                    Modifier
                } else {
                    Modifier.orbitHorizontalScrollDrawerArbitration(horizontalScrollState)
                }
                val scrollModifier = if (commandExpanded) {
                    Modifier
                        .heightIn(max = 220.dp)
                        .verticalScroll(expandedVerticalScrollState)
                } else {
                    Modifier.horizontalScroll(horizontalScrollState)
                }
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(innerShape)
                        .background(colors.code, innerShape)
                        .border(OrbitSpacing.hairline, colors.borderDefault, innerShape)
                        .then(arbitrationModifier)
                        .clickable(
                            role = Role.Button,
                            onClickLabel = toggleLabel,
                        ) {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            commandExpanded = !commandExpanded
                        }
                        .then(scrollModifier)
                        .padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    Text(
                        text = permission.commandOrPath,
                        style = typography.code,
                        color = colors.fgPrimary,
                        softWrap = commandExpanded,
                        maxLines = if (commandExpanded) 24 else 3,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            FlowRow(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                decisions.forEachIndexed { index, rawDecision ->
                    val isDeny = isDenyDecision(rawDecision)
                    val isPrimary = index == primaryDecisionIndex && !isDeny
                    val isBusyThis = submittedDecision == rawDecision
                    val buttonLabel = formatDecisionLabel(rawDecision)
                    val onClickDecision = {
                        if (!isSubmitting) {
                            submittedDecision = rawDecision
                            haptics.perform(
                                if (isDeny) OrbitHapticTier.WARNING else OrbitHapticTier.ACTION,
                            )
                            onResolve(permission.requestId, rawDecision)
                        }
                    }

                    when {
                        isPrimary -> {
                            Button(
                                onClick = onClickDecision,
                                enabled = !isSubmitting,
                                shape = innerShape,
                                colors = ButtonDefaults.buttonColors(
                                    containerColor = colors.primary,
                                    contentColor = colors.onPrimary,
                                    disabledContainerColor = if (isBusyThis) {
                                        colors.primary.copy(alpha = 0.72f)
                                    } else {
                                        colors.tonalContainer
                                    },
                                    disabledContentColor = if (isBusyThis) {
                                        colors.onPrimary
                                    } else {
                                        colors.fgMuted
                                    },
                                ),
                                elevation = ButtonDefaults.buttonElevation(
                                    defaultElevation = 0.dp,
                                    pressedElevation = 0.dp,
                                    focusedElevation = 0.dp,
                                    hoveredElevation = 0.dp,
                                    disabledElevation = 0.dp,
                                ),
                                contentPadding = DECISION_BUTTON_CONTENT_PADDING,
                                modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
                            ) {
                                DecisionButtonContent(
                                    label = buttonLabel,
                                    busy = isBusyThis,
                                    spinnerColor = colors.onPrimary,
                                )
                            }
                        }
                        isDeny -> {
                            OutlinedButton(
                                onClick = onClickDecision,
                                enabled = !isSubmitting,
                                shape = innerShape,
                                colors = ButtonDefaults.outlinedButtonColors(
                                    containerColor = Color.Transparent,
                                    contentColor = colors.dangerRemoved,
                                    disabledContainerColor = Color.Transparent,
                                    disabledContentColor = if (isBusyThis) {
                                        colors.dangerRemoved.copy(alpha = 0.72f)
                                    } else {
                                        colors.fgMuted
                                    },
                                ),
                                border = BorderStroke(
                                    1.dp,
                                    if (isSubmitting && !isBusyThis) {
                                        colors.hairline
                                    } else {
                                        colors.dangerRemoved.copy(alpha = 0.42f)
                                    },
                                ),
                                contentPadding = DECISION_BUTTON_CONTENT_PADDING,
                                modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
                            ) {
                                DecisionButtonContent(
                                    label = buttonLabel,
                                    busy = isBusyThis,
                                    spinnerColor = colors.dangerRemoved,
                                )
                            }
                        }
                        else -> {
                            FilledTonalButton(
                                onClick = onClickDecision,
                                enabled = !isSubmitting,
                                shape = innerShape,
                                colors = ButtonDefaults.filledTonalButtonColors(
                                    containerColor = colors.tonalContainer,
                                    contentColor = colors.fgPrimary,
                                    disabledContainerColor = colors.subtleFill,
                                    disabledContentColor = colors.fgMuted,
                                ),
                                contentPadding = DECISION_BUTTON_CONTENT_PADDING,
                                modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
                            ) {
                                DecisionButtonContent(
                                    label = buttonLabel,
                                    busy = isBusyThis,
                                    spinnerColor = colors.fgPrimary,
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
private fun DecisionButtonContent(
    label: String,
    busy: Boolean,
    spinnerColor: Color,
) {
    if (busy) {
        CircularProgressIndicator(
            modifier = Modifier.size(14.dp),
            strokeWidth = 1.8.dp,
            color = spinnerColor,
        )
        Spacer(modifier = Modifier.width(6.dp))
    }
    Text(
        text = label,
        style = OrbitTheme.typography.subheadSemiBold,
        maxLines = 2,
        overflow = TextOverflow.Ellipsis,
    )
}

@Composable
private fun formatDecisionLabel(raw: String): String = when (raw.lowercase(Locale.ROOT)) {
    "allow", "allow_once", "approve", "once" -> "Allow Once"
    "allow_session", "allow_for_session", "always", "allow_always" -> "Allow Session"
    "deny", "reject", "cancel" -> stringResource(R.string.wave1_shell_briefing_deny)
    else -> raw.replace('_', ' ').replaceFirstChar { ch ->
        if (ch.isLowerCase()) ch.titlecase(Locale.ROOT) else ch.toString()
    }
}

@Composable
private fun QuestionDecisionCard(
    request: FfiTimelineItem.QuestionRequest,
    activeIndex: Int,
    totalCount: Int,
    onStepPrev: () -> Unit,
    onStepNext: () -> Unit,
    onSubmit: (requestId: String, answers: List<List<String>>) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val cardShape = RoundedCornerShape(OrbitRadius.composer)
    val innerShape = RoundedCornerShape(OrbitRadius.md)
    val checkboxShape = RoundedCornerShape(OrbitRadius.xs)

    val selections = remember(request.requestId) {
        mutableStateMapOf<Int, Set<String>>()
    }
    var customAnswer by remember(request.requestId) { mutableStateOf("") }
    var isSubmitting by remember(request.requestId) { mutableStateOf(false) }

    // Stale-lock safety: recover submit button if a network drop leaves the question unresolved.
    LaunchedEffect(request.requestId, isSubmitting) {
        if (isSubmitting) {
            delay(DECISION_SUBMIT_RESET_MS)
            isSubmitting = false
        }
    }

    val topHeaderLabel = request.questions.firstOrNull()?.header?.takeIf { it.isNotBlank() }
        ?: "Input Requested"
    val canSubmit = customAnswer.isNotBlank() || selections.values.any { it.isNotEmpty() }

    val screenHeightDp = LocalConfiguration.current.screenHeightDp
    val maxBodyHeight = minOf(320f, screenHeightDp * 0.40f).coerceAtLeast(140f).dp
    val bodyScrollState = key(request.requestId) { rememberScrollState() }
    val indicatorSlotHeight = with(LocalDensity.current) {
        typography.subhead.lineHeight.toDp()
    }.coerceAtLeast(DECISION_INDICATOR_SIZE)

    fun performSubmit() {
        if (!canSubmit || isSubmitting) return
        isSubmitting = true
        focusManager.clearFocus()
        keyboardController?.hide()
        haptics.perform(OrbitHapticTier.ACTION)
        val compiled = request.questions.indices.map { idx ->
            val picked = selections[idx]?.toList().orEmpty()
            if (idx == 0 && customAnswer.isNotBlank()) {
                picked + customAnswer.trim()
            } else {
                picked
            }
        }
        onSubmit(request.requestId, compiled)
    }

    Surface(
        shape = cardShape,
        color = colors.elevated,
        tonalElevation = 0.dp,
        shadowElevation = if (colors.isDark) 3.dp else 4.dp,
        border = BorderStroke(1.dp, colors.borderDefault),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(OrbitSpacing.md),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                Row(
                    modifier = Modifier.weight(1f),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.MessageCircleQuestion,
                        contentDescription = null,
                        tint = colors.primary,
                        size = OrbitSpacing.iconSm,
                    )
                    Text(
                        text = topHeaderLabel,
                        style = typography.metaSemiBold,
                        color = colors.primary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                DecisionQueueStepperPill(
                    activeIndex = activeIndex,
                    totalCount = totalCount,
                    accentColor = colors.primary,
                    onStepPrev = onStepPrev,
                    onStepNext = onStepNext,
                )
            }

            // Natural unclipped height for compact questions (H-20), bounded by a viewport-aware
            // verticalScroll cap so multi-line options, 2.0x font scale, or an open IME never clip Submit.
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(max = maxBodyHeight)
                    .verticalScroll(bodyScrollState),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                request.questions.forEachIndexed { qIdx, q: FfiQuestionItem ->
                    if (qIdx > 0) {
                        q.header?.takeIf { it.isNotBlank() }?.let { hdr ->
                            Text(
                                text = hdr,
                                style = typography.metaSemiBold,
                                color = colors.fgSecondary,
                            )
                        }
                    }
                    Text(
                        text = q.question,
                        style = typography.subheadSemiBold,
                        color = colors.fgPrimary,
                    )

                    val selectedSet = selections[qIdx].orEmpty()
                    val groupModifier = if (q.isMultiSelect) {
                        Modifier.fillMaxWidth()
                    } else {
                        Modifier
                            .fillMaxWidth()
                            .selectableGroup()
                    }
                    Column(
                        modifier = groupModifier,
                        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    ) {
                        q.options.forEach { opt ->
                            val isSelected = opt in selectedSet
                            val onToggleOption = {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                val next = if (q.isMultiSelect) {
                                    if (isSelected) selectedSet - opt else selectedSet + opt
                                } else {
                                    if (isSelected) emptySet() else setOf(opt)
                                }
                                selections[qIdx] = next
                            }
                            val interactionModifier = if (q.isMultiSelect) {
                                Modifier.toggleable(
                                    value = isSelected,
                                    enabled = !isSubmitting,
                                    role = Role.Checkbox,
                                    onValueChange = { onToggleOption() },
                                )
                            } else {
                                Modifier.selectable(
                                    selected = isSelected,
                                    enabled = !isSubmitting,
                                    role = Role.RadioButton,
                                    onClick = onToggleOption,
                                )
                            }
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .clip(innerShape)
                                    .background(
                                        if (isSelected) colors.tonalContainer else colors.code,
                                        innerShape,
                                    )
                                    .border(
                                        if (isSelected) 1.dp else OrbitSpacing.hairline,
                                        if (isSelected) colors.borderStrong else colors.borderDefault,
                                        innerShape,
                                    )
                                    .then(interactionModifier)
                                    .padding(
                                        horizontal = OrbitSpacing.md,
                                        vertical = DECISION_OPTION_VERTICAL_PADDING,
                                    ),
                                verticalAlignment = Alignment.Top,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                Box(
                                    modifier = Modifier.height(indicatorSlotHeight),
                                    contentAlignment = Alignment.Center,
                                ) {
                                    if (q.isMultiSelect) {
                                        Box(
                                            modifier = Modifier
                                                .size(DECISION_INDICATOR_SIZE)
                                                .clip(checkboxShape)
                                                .background(
                                                    if (isSelected) colors.primary else Color.Transparent,
                                                    checkboxShape,
                                                )
                                                .border(
                                                    1.5.dp,
                                                    if (isSelected) colors.primary else colors.fgSecondary,
                                                    checkboxShape,
                                                ),
                                            contentAlignment = Alignment.Center,
                                        ) {
                                            if (isSelected) {
                                                OrbitLucideIcon(
                                                    iconRes = OrbitLucideIcons.Check,
                                                    contentDescription = null,
                                                    tint = colors.onPrimary,
                                                    size = DECISION_CHECK_ICON_SIZE,
                                                )
                                            }
                                        }
                                    } else {
                                        Box(
                                            modifier = Modifier
                                                .size(DECISION_INDICATOR_SIZE)
                                                .clip(CircleShape)
                                                .border(
                                                    1.5.dp,
                                                    if (isSelected) colors.primary else colors.fgSecondary,
                                                    CircleShape,
                                                ),
                                            contentAlignment = Alignment.Center,
                                        ) {
                                            if (isSelected) {
                                                Box(
                                                    modifier = Modifier
                                                        .size(DECISION_RADIO_DOT_SIZE)
                                                        .clip(CircleShape)
                                                        .background(colors.primary, CircleShape),
                                                )
                                            }
                                        }
                                    }
                                }
                                Text(
                                    text = opt,
                                    style = if (isSelected) typography.subheadSemiBold else typography.subheadMedium,
                                    color = colors.fgPrimary,
                                    modifier = Modifier.weight(1f),
                                )
                            }
                        }
                    }

                    if (qIdx < request.questions.lastIndex) {
                        HorizontalDivider(thickness = OrbitSpacing.hairline, color = colors.hairline)
                    }
                }
            }

            // Optional "Custom answer…" text field row + Material 3 Submit CTA matching Desktop
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            ) {
                BasicTextField(
                    value = customAnswer,
                    onValueChange = { customAnswer = it },
                    enabled = !isSubmitting,
                    textStyle = typography.subhead.copy(color = colors.fgPrimary),
                    cursorBrush = SolidColor(colors.primary),
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                    keyboardActions = KeyboardActions(onSend = { performSubmit() }),
                    modifier = Modifier.weight(1f),
                    decorationBox = { innerTextField ->
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = OrbitSpacing.touchTarget)
                                .clip(innerShape)
                                .background(colors.code, innerShape)
                                .border(OrbitSpacing.hairline, colors.borderDefault, innerShape)
                                .padding(
                                    horizontal = OrbitSpacing.md,
                                    vertical = DECISION_OPTION_VERTICAL_PADDING,
                                ),
                            contentAlignment = Alignment.CenterStart,
                        ) {
                            if (customAnswer.isEmpty()) {
                                Text(
                                    text = "Custom answer…",
                                    style = typography.subhead,
                                    color = colors.fgMuted,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            innerTextField()
                        }
                    },
                )

                Button(
                    onClick = { performSubmit() },
                    enabled = canSubmit && !isSubmitting,
                    shape = innerShape,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = colors.primary,
                        contentColor = colors.onPrimary,
                        disabledContainerColor = if (isSubmitting) {
                            colors.primary.copy(alpha = 0.72f)
                        } else {
                            colors.tonalContainer
                        },
                        disabledContentColor = if (isSubmitting) {
                            colors.onPrimary
                        } else {
                            colors.fgMuted
                        },
                    ),
                    elevation = ButtonDefaults.buttonElevation(
                        defaultElevation = 0.dp,
                        pressedElevation = 0.dp,
                        focusedElevation = 0.dp,
                        hoveredElevation = 0.dp,
                        disabledElevation = 0.dp,
                    ),
                    contentPadding = PaddingValues(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                    modifier = Modifier.heightIn(min = OrbitSpacing.touchTarget),
                ) {
                    if (isSubmitting) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(14.dp),
                            strokeWidth = 1.8.dp,
                            color = colors.onPrimary,
                        )
                    } else {
                        Text(
                            text = "Submit",
                            style = typography.subheadSemiBold,
                            maxLines = 1,
                            softWrap = false,
                        )
                    }
                }
            }
        }
    }
}
