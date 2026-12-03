package dev.orbit.android.ui.composer

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberReducedMotion
import kotlinx.coroutines.delay
import uniffi.orbit_ffi_uniffi.FfiGoalControlAction
import uniffi.orbit_ffi_uniffi.FfiGoalRunRecord
import uniffi.orbit_ffi_uniffi.FfiGoalStatus

private const val GOAL_SUCCEEDED_AUTO_DISMISS_MS = 2_800L
private const val GOAL_SUCCEEDED_FRESH_HANDOFF_MS = 10_000L
private const val GOAL_DISMISSED_MAX_IDS = 64

private data class GoalShelfState(
    val visibleGoal: FfiGoalRunRecord? = null,
    val seenLiveActiveGoalId: String? = null,
    val pendingSucceededSinceMs: Long? = null,
    val expanded: Boolean = false,
)

private data class GoalTailSnapshot(
    val scopeKey: String,
    val tailTurnKey: String,
    val turnCount: Int,
)

private data class GoalReconcileOutcome(
    val state: GoalShelfState,
    val autoDismissGoalId: String? = null,
)

internal fun isGoalActiveOrPaused(status: FfiGoalStatus): Boolean =
    status == FfiGoalStatus.RUNNING ||
        status == FfiGoalStatus.VERIFYING ||
        status == FfiGoalStatus.PAUSED

internal fun selectSessionGoalRun(
    goals: List<FfiGoalRunRecord>,
    agentId: String?,
): FfiGoalRunRecord? {
    val cleanAgent = agentId?.trim().orEmpty()
    if (cleanAgent.isEmpty() || goals.isEmpty()) return null
    var activeMatch: FfiGoalRunRecord? = null
    var latestMatch: FfiGoalRunRecord? = null
    for (goal in goals) {
        if (goal.agentId != cleanAgent) continue
        if (isGoalActiveOrPaused(goal.status)) {
            if (activeMatch == null || goal.updatedAtMs >= activeMatch.updatedAtMs) {
                activeMatch = goal
            }
        }
        if (latestMatch == null || goal.updatedAtMs >= latestMatch.updatedAtMs) {
            latestMatch = goal
        }
    }
    return activeMatch ?: latestMatch
}

internal fun resolveGoalElapsedSecs(goal: FfiGoalRunRecord, nowMs: Long): Long {
    val recorded = goal.activeDurationSecs.toLong().coerceAtLeast(0L)
    val startedMs = goal.startedAtMs.toLong()
    val updatedMs = goal.updatedAtMs.toLong()
    if (goal.status == FfiGoalStatus.RUNNING || goal.status == FfiGoalStatus.VERIFYING) {
        if (recorded > 0L) {
            val delta = ((nowMs - updatedMs) / 1_000L).coerceAtLeast(0L)
            return recorded + delta
        }
        val anchor = if (updatedMs > startedMs) startedMs else updatedMs
        return ((nowMs - anchor) / 1_000L).coerceAtLeast(0L)
    }
    if (recorded > 0L) return recorded
    val endMs = goal.finishedAtMs?.toLong()?.takeIf { it > 0L } ?: updatedMs
    return ((endMs - startedMs) / 1_000L).coerceAtLeast(0L)
}

internal fun formatGoalDuration(totalSecs: Long): String {
    val safe = totalSecs.coerceAtLeast(0L)
    if (safe < 60L) return "${safe}s"
    val mins = safe / 60L
    val remSecs = safe % 60L
    if (mins < 60L) return if (remSecs > 0L) "${mins}m ${remSecs}s" else "${mins}m"
    val hours = mins / 60L
    val remMins = mins % 60L
    if (hours < 24L) return if (remMins > 0L) "${hours}h ${remMins}m" else "${hours}h"
    val days = hours / 24L
    val remHours = hours % 24L
    return if (remHours > 0L) "${days}d ${remHours}h" else "${days}d"
}

private fun reconcileGoalShelf(
    prev: GoalShelfState,
    goal: FfiGoalRunRecord?,
    nowMs: Long,
    dismissedGoalIds: Set<String>,
    newTurnStarted: Boolean,
): GoalReconcileOutcome {
    if (goal == null) {
        return GoalReconcileOutcome(GoalShelfState())
    }
    val prevVisibleId = prev.visibleGoal?.goalId
    val isSameGoal = prevVisibleId == goal.goalId
    val nextExpanded = if (isSameGoal) prev.expanded else false

    if (goal.goalId in dismissedGoalIds) {
        return GoalReconcileOutcome(
            GoalShelfState(
                visibleGoal = null,
                seenLiveActiveGoalId = if (prev.seenLiveActiveGoalId == goal.goalId) null else prev.seenLiveActiveGoalId,
                pendingSucceededSinceMs = null,
                expanded = false,
            )
        )
    }

    if (isGoalActiveOrPaused(goal.status)) {
        return GoalReconcileOutcome(
            GoalShelfState(
                visibleGoal = goal,
                seenLiveActiveGoalId = goal.goalId,
                pendingSucceededSinceMs = null,
                expanded = nextExpanded,
            )
        )
    }

    if (goal.status == FfiGoalStatus.SUCCEEDED) {
        val wasObservedLive = prev.seenLiveActiveGoalId == goal.goalId
        val alreadyShowing = isSameGoal
        val finishedMs = goal.finishedAtMs?.toLong()?.takeIf { it > 0L } ?: goal.updatedAtMs.toLong()
        val isFreshHandoff = finishedMs > 0L &&
            nowMs >= finishedMs &&
            (nowMs - finishedMs) <= GOAL_SUCCEEDED_FRESH_HANDOFF_MS

        if (!wasObservedLive && !alreadyShowing && !isFreshHandoff) {
            return GoalReconcileOutcome(
                GoalShelfState(
                    visibleGoal = null,
                    seenLiveActiveGoalId = prev.seenLiveActiveGoalId,
                    pendingSucceededSinceMs = null,
                    expanded = false,
                )
            )
        }

        if (newTurnStarted) {
            return GoalReconcileOutcome(
                state = GoalShelfState(),
                autoDismissGoalId = goal.goalId,
            )
        }

        val sinceMs = if (isSameGoal && prev.pendingSucceededSinceMs != null) {
            prev.pendingSucceededSinceMs
        } else {
            nowMs
        }

        if (!nextExpanded && (nowMs - sinceMs) >= GOAL_SUCCEEDED_AUTO_DISMISS_MS) {
            return GoalReconcileOutcome(
                state = GoalShelfState(),
                autoDismissGoalId = goal.goalId,
            )
        }

        return GoalReconcileOutcome(
            GoalShelfState(
                visibleGoal = goal,
                seenLiveActiveGoalId = goal.goalId,
                pendingSucceededSinceMs = sinceMs,
                expanded = nextExpanded,
            )
        )
    }

    return GoalReconcileOutcome(
        GoalShelfState(
            visibleGoal = null,
            seenLiveActiveGoalId = if (prev.seenLiveActiveGoalId == goal.goalId) null else prev.seenLiveActiveGoalId,
            pendingSucceededSinceMs = null,
            expanded = false,
        )
    )
}

@Composable
fun ComposerGoalShelf(
    hostId: String?,
    agentId: String?,
    goalRuns: List<FfiGoalRunRecord>,
    tailTurnKey: String,
    turnCount: Int,
    onControlGoal: (goalId: String, action: FfiGoalControlAction) -> Unit,
    syncedDismissedGoalIds: List<String> = emptyList(),
    onDismissGoal: (goalId: String) -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val cleanHost = hostId?.trim().orEmpty()
    val cleanAgent = agentId?.trim().orEmpty()
    if (cleanHost.isEmpty() || cleanAgent.isEmpty()) return

    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current
    val reducedMotion = rememberReducedMotion()
    val scopeKey = "$cleanHost::$cleanAgent"

    var dismissedGoalIds by remember(cleanHost) { mutableStateOf(syncedDismissedGoalIds) }
    LaunchedEffect(cleanHost, syncedDismissedGoalIds) {
        if (syncedDismissedGoalIds.isNotEmpty()) {
            val merged = (dismissedGoalIds + syncedDismissedGoalIds).distinct().takeLast(GOAL_DISMISSED_MAX_IDS)
            if (merged != dismissedGoalIds) {
                dismissedGoalIds = merged
            }
        }
    }
    var shelfState by remember(scopeKey) { mutableStateOf(GoalShelfState()) }
    var lastTail by remember(scopeKey) { mutableStateOf<GoalTailSnapshot?>(null) }
    var nowMs by remember(scopeKey) { mutableLongStateOf(System.currentTimeMillis()) }

    val sessionGoal = remember(goalRuns, cleanAgent) {
        selectSessionGoalRun(goalRuns, cleanAgent)
    }

    LaunchedEffect(scopeKey, sessionGoal, dismissedGoalIds, tailTurnKey, turnCount) {
        val currentNow = System.currentTimeMillis()
        nowMs = currentNow
        val prevTail = lastTail
        val newTurnStarted = prevTail != null &&
            prevTail.scopeKey == scopeKey &&
            prevTail.tailTurnKey.isNotEmpty() &&
            tailTurnKey.isNotEmpty() &&
            tailTurnKey != prevTail.tailTurnKey &&
            turnCount >= prevTail.turnCount
        lastTail = GoalTailSnapshot(scopeKey = scopeKey, tailTurnKey = tailTurnKey, turnCount = turnCount)

        val outcome = reconcileGoalShelf(
            prev = shelfState,
            goal = sessionGoal,
            nowMs = currentNow,
            dismissedGoalIds = dismissedGoalIds.toSet(),
            newTurnStarted = newTurnStarted,
        )
        shelfState = outcome.state
        outcome.autoDismissGoalId?.let { autoId ->
            if (autoId !in dismissedGoalIds) {
                dismissedGoalIds = (dismissedGoalIds + autoId).takeLast(GOAL_DISMISSED_MAX_IDS)
            }
            onDismissGoal(autoId)
        }
    }

    val visibleGoal = shelfState.visibleGoal
    // Auto-dismiss freshly completed goal after 2.8s while collapsed
    LaunchedEffect(visibleGoal?.goalId, visibleGoal?.status, shelfState.pendingSucceededSinceMs, shelfState.expanded) {
        val sinceMs = shelfState.pendingSucceededSinceMs ?: return@LaunchedEffect
        if (visibleGoal == null || visibleGoal.status != FfiGoalStatus.SUCCEEDED || shelfState.expanded) {
            return@LaunchedEffect
        }
        val elapsed = (System.currentTimeMillis() - sinceMs).coerceAtLeast(0L)
        val remaining = (GOAL_SUCCEEDED_AUTO_DISMISS_MS - elapsed).coerceAtLeast(0L)
        delay(remaining + 25L)
        val checkNow = System.currentTimeMillis()
        nowMs = checkNow
        val outcome = reconcileGoalShelf(
            prev = shelfState,
            goal = sessionGoal,
            nowMs = checkNow,
            dismissedGoalIds = dismissedGoalIds.toSet(),
            newTurnStarted = false,
        )
        shelfState = outcome.state
        outcome.autoDismissGoalId?.let { autoId ->
            if (autoId !in dismissedGoalIds) {
                dismissedGoalIds = (dismissedGoalIds + autoId).takeLast(GOAL_DISMISSED_MAX_IDS)
            }
            onDismissGoal(autoId)
        }
    }

    // Live 1s elapsed timer while goal is running or verifying
    LaunchedEffect(visibleGoal?.goalId, visibleGoal?.status) {
        if (visibleGoal == null) return@LaunchedEffect
        if (visibleGoal.status != FfiGoalStatus.RUNNING && visibleGoal.status != FfiGoalStatus.VERIFYING) {
            return@LaunchedEffect
        }
        while (true) {
            delay(1_000L)
            nowMs = System.currentTimeMillis()
        }
    }

    if (visibleGoal == null) return

    val statusText = when (visibleGoal.status) {
        FfiGoalStatus.VERIFYING -> stringResource(R.string.goal_shelf_status_verifying)
        FfiGoalStatus.PAUSED -> stringResource(R.string.goal_shelf_status_paused)
        FfiGoalStatus.SUCCEEDED -> stringResource(R.string.goal_shelf_status_complete)
        else -> stringResource(R.string.goal_shelf_status_active)
    }
    val statusTone = when (visibleGoal.status) {
        FfiGoalStatus.SUCCEEDED -> colors.directAdded
        FfiGoalStatus.PAUSED -> colors.warning
        else -> colors.fgSecondary
    }
    val statusPillBg = when (visibleGoal.status) {
        FfiGoalStatus.SUCCEEDED -> colors.directAdded.copy(alpha = 0.14f)
        FfiGoalStatus.PAUSED -> colors.warning.copy(alpha = 0.14f)
        else -> colors.subtleFill
    }

    val criteriaPassed = remember(visibleGoal.criteria) {
        visibleGoal.criteria.count { it.passed }
    }
    val criteriaTotal = visibleGoal.criteria.size
    val elapsedLabel = formatGoalDuration(resolveGoalElapsedSecs(visibleGoal, nowMs))
    val chevronRotation by animateFloatAsState(
        targetValue = if (shelfState.expanded) 180f else 0f,
        animationSpec = OrbitMotion.uiSpec(reducedMotion),
        label = "goalShelfChevron",
    )

    val shelfShape = RoundedCornerShape(OrbitRadius.lg + 2.dp)
    val expandDesc = stringResource(
        if (shelfState.expanded) R.string.goal_shelf_collapse_a11y else R.string.goal_shelf_expand_a11y
    )
    val dismissDesc = stringResource(R.string.goal_shelf_dismiss_a11y)

    Surface(
        shape = shelfShape,
        color = colors.elevated,
        tonalElevation = 0.dp,
        shadowElevation = if (colors.isDark) 1.dp else 2.dp,
        border = BorderStroke(1.dp, colors.borderDefault),
        modifier = modifier.fillMaxWidth(),
    ) {
        Column(modifier = Modifier.fillMaxWidth()) {
            // Single-line compact docked header
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 38.dp)
                    .clickable {
                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                        shelfState = shelfState.copy(expanded = !shelfState.expanded)
                    }
                    .semantics {
                        contentDescription = expandDesc
                        role = Role.Button
                    }
                    .padding(start = OrbitSpacing.md, end = OrbitSpacing.xs, top = 4.dp, bottom = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp),
            ) {
                when (visibleGoal.status) {
                    FfiGoalStatus.RUNNING, FfiGoalStatus.VERIFYING -> {
                        CircularProgressIndicator(
                            modifier = Modifier.size(13.dp),
                            strokeWidth = 1.6.dp,
                            color = colors.fgSecondary,
                        )
                    }
                    FfiGoalStatus.PAUSED -> {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.CirclePause,
                            contentDescription = null,
                            tint = colors.warning,
                            size = 14.dp,
                        )
                    }
                    FfiGoalStatus.SUCCEEDED -> {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.CircleCheck,
                            contentDescription = null,
                            tint = colors.directAdded,
                            size = 14.dp,
                        )
                    }
                    else -> {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Target,
                            contentDescription = null,
                            tint = colors.primary,
                            size = 14.dp,
                        )
                    }
                }

                Text(
                    text = statusText,
                    style = typography.metaMedium,
                    color = statusTone,
                    maxLines = 1,
                    modifier = Modifier
                        .clip(RoundedCornerShape(6.dp))
                        .background(statusPillBg, RoundedCornerShape(6.dp))
                        .padding(horizontal = 6.dp, vertical = 2.dp),
                )

                Text(
                    text = visibleGoal.objective,
                    style = typography.meta,
                    color = colors.fgPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )

                val progressBadge = if (criteriaTotal > 0) {
                    "$criteriaPassed/$criteriaTotal"
                } else {
                    stringResource(
                        R.string.goal_shelf_iteration_badge,
                        visibleGoal.currentIteration.toInt(),
                        visibleGoal.maxIterations.toInt(),
                    )
                }
                Text(
                    text = progressBadge,
                    style = typography.codeMedium,
                    color = colors.fgMuted,
                    maxLines = 1,
                )

                Text(
                    text = elapsedLabel,
                    style = typography.code,
                    color = colors.fgMuted,
                    maxLines = 1,
                )

                OrbitLucideIcon(
                    iconRes = OrbitLucideIcons.ChevronDown,
                    contentDescription = null,
                    tint = colors.fgMuted,
                    size = 13.dp,
                    modifier = Modifier.rotate(chevronRotation),
                )

                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .clickable {
                            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                            val gid = visibleGoal.goalId
                            if (gid !in dismissedGoalIds) {
                                dismissedGoalIds = (dismissedGoalIds + gid).takeLast(GOAL_DISMISSED_MAX_IDS)
                            }
                            onDismissGoal(gid)
                            shelfState = GoalShelfState()
                        }
                        .semantics {
                            contentDescription = dismissDesc
                            role = Role.Button
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.X,
                        contentDescription = null,
                        tint = colors.fgMuted,
                        size = 12.dp,
                    )
                }
            }

            AnimatedVisibility(
                visible = shelfState.expanded,
                enter = expandVertically(OrbitMotion.uiSpec(reducedMotion)) + fadeIn(OrbitMotion.uiSpec(reducedMotion)),
                exit = shrinkVertically(OrbitMotion.exitSpec(reducedMotion)) + fadeOut(OrbitMotion.exitSpec(reducedMotion)),
            ) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(
                            start = OrbitSpacing.md,
                            end = OrbitSpacing.md,
                            bottom = OrbitSpacing.sm,
                            top = 2.dp,
                        ),
                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                ) {
                    Text(
                        text = visibleGoal.objective,
                        style = typography.subheadMedium,
                        color = colors.fgPrimary,
                    )

                    if (visibleGoal.criteria.isNotEmpty()) {
                        Column(
                            modifier = Modifier.fillMaxWidth(),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            visibleGoal.criteria.forEach { criterion ->
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = if (criterion.passed) {
                                            OrbitLucideIcons.CircleCheck
                                        } else {
                                            OrbitLucideIcons.Circle
                                        },
                                        contentDescription = null,
                                        tint = if (criterion.passed) colors.directAdded else colors.fgMuted,
                                        size = 13.dp,
                                    )
                                    Text(
                                        text = criterion.label,
                                        style = typography.meta,
                                        color = if (criterion.passed) colors.fgMuted else colors.fgPrimary,
                                        modifier = Modifier.weight(1f),
                                    )
                                }
                            }
                        }
                    }

                    val pauseReason = visibleGoal.pauseReason?.trim()
                    if (visibleGoal.status == FfiGoalStatus.PAUSED && !pauseReason.isNullOrEmpty()) {
                        Text(
                            text = pauseReason,
                            style = typography.meta,
                            color = colors.warning,
                        )
                    }

                    if (visibleGoal.status != FfiGoalStatus.SUCCEEDED) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs + 2.dp),
                        ) {
                            if (visibleGoal.status == FfiGoalStatus.PAUSED) {
                                GoalControlPill(
                                    iconRes = OrbitLucideIcons.Play,
                                    label = stringResource(R.string.goal_shelf_action_resume),
                                    containerColor = colors.primary,
                                    contentColor = colors.onPrimary,
                                    onClick = {
                                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                        onControlGoal(visibleGoal.goalId, FfiGoalControlAction.RESUME)
                                    },
                                )
                            } else {
                                GoalControlPill(
                                    iconRes = OrbitLucideIcons.Pause,
                                    label = stringResource(R.string.goal_shelf_action_pause),
                                    containerColor = colors.subtleFill,
                                    contentColor = colors.fgPrimary,
                                    borderColor = colors.hairline,
                                    onClick = {
                                        haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                        onControlGoal(visibleGoal.goalId, FfiGoalControlAction.PAUSE)
                                    },
                                )
                            }

                            GoalControlPill(
                                iconRes = OrbitLucideIcons.Square,
                                label = stringResource(R.string.goal_shelf_action_stop),
                                containerColor = colors.diffRemovedBg,
                                contentColor = colors.dangerRemoved,
                                onClick = {
                                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                    onControlGoal(visibleGoal.goalId, FfiGoalControlAction.CANCEL)
                                },
                            )

                            Spacer(modifier = Modifier.weight(1f))

                            Text(
                                text = stringResource(
                                    R.string.goal_shelf_iteration_badge,
                                    visibleGoal.currentIteration.toInt(),
                                    visibleGoal.maxIterations.toInt(),
                                ),
                                style = typography.code,
                                color = colors.fgMuted,
                                maxLines = 1,
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun GoalControlPill(
    iconRes: Int,
    label: String,
    containerColor: Color,
    contentColor: Color,
    borderColor: Color? = null,
    onClick: () -> Unit,
) {
    val typography = OrbitTheme.typography
    Row(
        modifier = Modifier
            .height(30.dp)
            .clip(CircleShape)
            .background(containerColor, CircleShape)
            .then(
                if (borderColor != null) {
                    Modifier.border(OrbitSpacing.hairline, borderColor, CircleShape)
                } else {
                    Modifier
                }
            )
            .clickable(onClick = onClick)
            .padding(horizontal = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        OrbitLucideIcon(
            iconRes = iconRes,
            contentDescription = null,
            tint = contentColor,
            size = 11.dp,
        )
        Text(
            text = label,
            style = typography.metaMedium,
            color = contentColor,
            maxLines = 1,
        )
    }
}
