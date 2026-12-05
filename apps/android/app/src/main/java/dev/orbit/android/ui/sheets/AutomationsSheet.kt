package dev.orbit.android.ui.sheets

import androidx.activity.compose.BackHandler
import androidx.annotation.DrawableRes
import androidx.annotation.StringRes
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.runScopedCoreRpc
import dev.orbit.android.store.scheduleRunsCacheKey
import dev.orbit.android.store.updateSchedule
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitGroupedSectionHeader
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import dev.orbit.android.ui.theme.rememberReducedMotionEnabled
import java.time.Instant
import java.time.OffsetDateTime
import java.util.Locale
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiConditionalTimerRecord
import uniffi.orbit_ffi_uniffi.FfiConditionalTimerState
import uniffi.orbit_ffi_uniffi.FfiGoalControlAction
import uniffi.orbit_ffi_uniffi.FfiGoalRunRecord
import uniffi.orbit_ffi_uniffi.FfiGoalStatus
import uniffi.orbit_ffi_uniffi.FfiMonitorKind
import uniffi.orbit_ffi_uniffi.FfiMonitorStatus
import uniffi.orbit_ffi_uniffi.FfiMonitorWatchRecord
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiScheduleRunRecord
import uniffi.orbit_ffi_uniffi.FfiScheduleRunStatus
import uniffi.orbit_ffi_uniffi.FfiScheduleSpec
import uniffi.orbit_ffi_uniffi.FfiScheduleStatus
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiWorkflowKind
import uniffi.orbit_ffi_uniffi.FfiWorkflowRunRecord
import uniffi.orbit_ffi_uniffi.FfiWorkflowRunStatus
import uniffi.orbit_ffi_uniffi.FfiWorkflowStepStatus
import uniffi.orbit_ffi_uniffi.MonitorKind
import uniffi.orbit_ffi_uniffi.TimerCondition

// ---------------------------------------------------------------------------
// Automations Navigation & Filter Model (H-48, H-49, H-50)
// ---------------------------------------------------------------------------

private val WHITESPACE_SPLIT_REGEX = Regex("\\s+")
private val AutomationPillRipple = ripple(bounded = true)

private fun AutomationListEntry.entityId(): String = when (this) {
    is AutomationListEntry.ScheduleEntry -> spec.scheduleId
    is AutomationListEntry.GoalEntry -> goal.goalId
    is AutomationListEntry.TimerEntry -> timer.timerId
    is AutomationListEntry.MonitorEntry -> monitor.monitorId
    is AutomationListEntry.WorkflowEntry -> workflow.runId
}

/**
 * Restrained capsule pill centered inside a full `48.dp` Material 3 interactive touch target
 * with bounded native circular ripple and semantic role/selection state.
 */
@Composable
private fun AutomationPillHitBox(
    onClick: () -> Unit,
    backgroundColor: Color,
    modifier: Modifier = Modifier,
    borderColor: Color? = null,
    enabled: Boolean = true,
    selected: Boolean? = null,
    visualMinHeight: Dp = 34.dp,
    horizontalPadding: Dp = 12.dp,
    verticalPadding: Dp = 6.dp,
    contentSpacing: Dp = 5.dp,
    content: @Composable RowScope.() -> Unit,
) {
    val interactionSource = remember { MutableInteractionSource() }
    val interactiveModifier = if (selected != null) {
        Modifier.selectable(
            selected = selected,
            enabled = enabled,
            interactionSource = interactionSource,
            indication = null,
            role = Role.Tab,
            onClick = onClick,
        )
    } else {
        Modifier.clickable(
            enabled = enabled,
            interactionSource = interactionSource,
            indication = null,
            role = Role.Button,
            onClick = onClick,
        )
    }
    Box(
        modifier = modifier
            .heightIn(min = OrbitSpacing.touchTarget)
            .widthIn(min = OrbitSpacing.touchTarget)
            .semantics(mergeDescendants = true) {}
            .then(interactiveModifier),
        contentAlignment = Alignment.Center,
    ) {
        Row(
            modifier = Modifier
                .heightIn(min = visualMinHeight)
                .clip(CircleShape)
                .background(backgroundColor, CircleShape)
                .then(
                    if (borderColor != null && borderColor != Color.Transparent) {
                        Modifier.border(OrbitSpacing.hairline, borderColor, CircleShape)
                    } else {
                        Modifier
                    },
                )
                .indication(interactionSource, AutomationPillRipple)
                .padding(horizontal = horizontalPadding, vertical = verticalPadding),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(contentSpacing),
            content = content,
        )
    }
}

private enum class AutomationFilter(@StringRes val labelRes: Int) {
    ALL(R.string.w2_auto_filter_all),
    SCHEDULES(R.string.w2_auto_filter_schedules),
    GOALS(R.string.w2_auto_filter_goals),
    TIMERS(R.string.w2_auto_filter_timers),
    MONITORS(R.string.w2_auto_filter_monitors),
    WORKFLOWS(R.string.w2_auto_filter_workflows),
}

private enum class AutomationKind(
    @StringRes val labelRes: Int,
    @DrawableRes val iconRes: Int,
) {
    SCHEDULE(R.string.w2_auto_detail_schedule, OrbitLucideIcons.Clock),
    GOAL(R.string.w2_auto_detail_goal, OrbitLucideIcons.Target),
    TIMER(R.string.w2_auto_detail_timer, OrbitLucideIcons.Timer),
    MONITOR(R.string.w2_auto_detail_monitor, OrbitLucideIcons.Zap),
    WORKFLOW(R.string.w2_auto_detail_workflow, OrbitLucideIcons.Workflow),
}

private sealed interface AutomationRoute {
    data object ListScreen : AutomationRoute
    data class Detail(val hostId: String, val kind: AutomationKind, val id: String) : AutomationRoute
    data class Create(
        val hostId: String,
        val initialKind: AutomationKind,
        val prefillName: String = "",
        val prefillCron: String = "0 9 * * *",
        val prefillPrompt: String = "",
    ) : AutomationRoute

    data class EditSchedule(val hostId: String, val scheduleId: String) : AutomationRoute
}

private sealed interface AutomationListEntry {
    val key: String
    val kind: AutomationKind
    val sortActiveRank: Int
    val sortTimestampMs: Long

    data class ScheduleEntry(
        val spec: FfiScheduleSpec,
        override val sortActiveRank: Int,
        override val sortTimestampMs: Long,
    ) : AutomationListEntry {
        override val key: String = "schedule:${spec.scheduleId}"
        override val kind: AutomationKind = AutomationKind.SCHEDULE
    }

    data class GoalEntry(
        val goal: FfiGoalRunRecord,
        override val sortActiveRank: Int,
        override val sortTimestampMs: Long,
    ) : AutomationListEntry {
        override val key: String = "goal:${goal.goalId}"
        override val kind: AutomationKind = AutomationKind.GOAL
    }

    data class TimerEntry(
        val timer: FfiConditionalTimerRecord,
        override val sortActiveRank: Int,
        override val sortTimestampMs: Long,
    ) : AutomationListEntry {
        override val key: String = "timer:${timer.timerId}"
        override val kind: AutomationKind = AutomationKind.TIMER
    }

    data class MonitorEntry(
        val monitor: FfiMonitorWatchRecord,
        override val sortActiveRank: Int,
        override val sortTimestampMs: Long,
    ) : AutomationListEntry {
        override val key: String = "monitor:${monitor.monitorId}"
        override val kind: AutomationKind = AutomationKind.MONITOR
    }

    data class WorkflowEntry(
        val workflow: FfiWorkflowRunRecord,
        override val sortActiveRank: Int,
        override val sortTimestampMs: Long,
    ) : AutomationListEntry {
        override val key: String = "workflow:${workflow.runId}"
        override val kind: AutomationKind = AutomationKind.WORKFLOW
    }
}

private data class AutomationTemplate(
    @StringRes val titleRes: Int,
    @StringRes val descRes: Int,
    @StringRes val promptRes: Int,
    val cronExpr: String,
    @DrawableRes val iconRes: Int,
)

private val AUTOMATION_TEMPLATES: List<AutomationTemplate> = listOf(
    AutomationTemplate(
        titleRes = R.string.w2_auto_tpl_daily_brief_title,
        descRes = R.string.w2_auto_tpl_daily_brief_desc,
        promptRes = R.string.w2_auto_tpl_daily_brief_prompt,
        cronExpr = "0 9 * * 1-5",
        iconRes = OrbitLucideIcons.Sparkles,
    ),
    AutomationTemplate(
        titleRes = R.string.w2_auto_tpl_diff_audit_title,
        descRes = R.string.w2_auto_tpl_diff_audit_desc,
        promptRes = R.string.w2_auto_tpl_diff_audit_prompt,
        cronExpr = "0 * * * *",
        iconRes = OrbitLucideIcons.Terminal,
    ),
    AutomationTemplate(
        titleRes = R.string.w2_auto_tpl_quality_gate_title,
        descRes = R.string.w2_auto_tpl_quality_gate_desc,
        promptRes = R.string.w2_auto_tpl_quality_gate_prompt,
        cronExpr = "0 9 * * *",
        iconRes = OrbitLucideIcons.AlarmClock,
    ),
)

// ---------------------------------------------------------------------------
// Standalone Full-Screen Minimalist Automations Page (H-48, H-49, H-50)
// ---------------------------------------------------------------------------

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AutomationsSheet(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    scheduleRunsById: Map<String, List<FfiScheduleRunRecord>>,
    activeCwd: String,
    defaultProvider: FfiProviderKind,
    onRefreshAll: (hostId: String) -> Unit,
    onCreateSchedule: (
        hostId: String,
        name: String,
        cronExpr: String,
        prompt: String,
        cwd: String,
        provider: FfiProviderKind,
        mode: FfiSessionMode,
        worktree: Boolean,
        archiveOnFinish: Boolean,
    ) -> Unit,
    onPauseSchedule: (hostId: String, scheduleId: String) -> Unit,
    onResumeSchedule: (hostId: String, scheduleId: String) -> Unit,
    onRunScheduleOnce: (hostId: String, scheduleId: String) -> Unit,
    onDeleteSchedule: (hostId: String, scheduleId: String) -> Unit,
    onFetchScheduleRuns: (hostId: String, scheduleId: String) -> Unit,
    onCancelTimer: (hostId: String, timerId: String) -> Unit,
    onFireTimerNow: (hostId: String, timerId: String) -> Unit,
    onControlGoal: (hostId: String, goalId: String, action: FfiGoalControlAction) -> Unit,
    onStopMonitor: (hostId: String, monitorId: String) -> Unit,
    onCancelWorkflow: (hostId: String, runId: String) -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotionEnabled()
    val focusManager = LocalFocusManager.current

    var targetHostId by remember {
        mutableStateOf(ui.selectedHostId ?: ui.hosts.firstOrNull()?.hostId.orEmpty())
    }
    LaunchedEffect(ui.hosts, ui.selectedHostId) {
        val currentValid = targetHostId.takeIf { id ->
            id.isNotBlank() && ui.hosts.any { it.hostId == id }
        }
        val next = currentValid
            ?: ui.selectedHostId?.takeIf { id -> ui.hosts.any { it.hostId == id } }
            ?: ui.hosts.firstOrNull()?.hostId.orEmpty()
        if (next != targetHostId) {
            targetHostId = next
        }
    }
    val resolvedHostId = remember(targetHostId, ui.selectedHostId, ui.hosts) {
        targetHostId.takeIf { id -> id.isNotBlank() && ui.hosts.any { it.hostId == id } }
            ?: ui.selectedHostId?.takeIf { id -> ui.hosts.any { it.hostId == id } }
            ?: ui.hosts.firstOrNull()?.hostId.orEmpty()
    }
    val targetDetail = remember(ui.hostDetail, ui.hostDetailsByHostId, resolvedHostId) {
        ui.detailForHost(resolvedHostId)
    }
    val schedules = targetDetail?.schedules.orEmpty()
    val conditionalTimers = targetDetail?.conditionalTimers.orEmpty()
    val goalRuns = targetDetail?.goalRuns.orEmpty()
    val monitorWatches = targetDetail?.monitorWatches.orEmpty()
    val workflowRuns = targetDetail?.workflowRuns.orEmpty()
    val targetCwd = remember(resolvedHostId, ui.selectedHostId, ui.projects, activeCwd, targetDetail) {
        if (resolvedHostId == ui.selectedHostId) {
            activeCwd
        } else {
            ui.projects.firstOrNull { it.hostId == resolvedHostId }?.directories?.firstOrNull()
                ?: targetDetail?.discoveredProjects?.firstOrNull()?.path
                ?: targetDetail?.workspaces?.firstOrNull()?.cwd
                ?: "~"
        }
    }

    var selectedFilter by remember { mutableStateOf(AutomationFilter.ALL) }
    var route by remember { mutableStateOf<AutomationRoute>(AutomationRoute.ListScreen) }
    var isPushTransition by remember { mutableStateOf(true) }
    var historyExpanded by remember { mutableStateOf(false) }
    var historyLimit by remember { mutableIntStateOf(10) }

    // If the host captured by an open Detail/Create/Edit sub-route disappears (unpaired),
    // return immediately to ListScreen rather than silently retargeting another host.
    LaunchedEffect(ui.hosts, route) {
        val pinnedHostId = when (val cur = route) {
            AutomationRoute.ListScreen -> null
            is AutomationRoute.Detail -> cur.hostId
            is AutomationRoute.Create -> cur.hostId
            is AutomationRoute.EditSchedule -> cur.hostId
        }
        if (pinnedHostId != null && ui.hosts.none { it.hostId == pinnedHostId }) {
            isPushTransition = false
            route = AutomationRoute.ListScreen
        }
    }

    fun hostStillPaired(hostId: String): Boolean =
        hostId.isNotBlank() && ui.hosts.any { it.hostId == hostId }

    fun cwdForHost(hostId: String): String {
        if (hostId == ui.selectedHostId) return activeCwd
        val detail = ui.detailForHost(hostId)
        return ui.projects.firstOrNull { it.hostId == hostId }?.directories?.firstOrNull()
            ?: detail?.discoveredProjects?.firstOrNull()?.path
            ?: detail?.workspaces?.firstOrNull()?.cwd
            ?: "~"
    }

    // Initial load when entering Automations or switching local target host
    LaunchedEffect(resolvedHostId) {
        if (resolvedHostId.isNotBlank()) {
            store.ensureHostDetailCached(resolvedHostId)
            onRefreshAll(resolvedHostId)
        }
    }

    suspend fun performPullRefresh() {
        val hid = resolvedHostId
        if (hid.isNotBlank()) {
            store.runScopedCoreRpc(
                hostId = hid,
                fallbackError = "Failed to refresh automations",
            ) { core, resolvedHost ->
                runCatching { core.refreshHost(resolvedHost) }
                runCatching { core.listConditionalTimers(resolvedHost, null, true) }
                runCatching { core.listGoalRuns(resolvedHost, null) }
                runCatching { core.listMonitorWatches(resolvedHost, null) }
                runCatching { core.listWorkflowRuns(resolvedHost, true) }
            }
            onRefreshAll(hid)
        }
    }

    fun navigateTo(next: AutomationRoute, push: Boolean = true) {
        focusManager.clearFocus()
        isPushTransition = push
        route = next
        haptics.perform(OrbitHapticTier.SELECTION)
    }

    fun handleBack() {
        focusManager.clearFocus()
        when (val current = route) {
            AutomationRoute.ListScreen -> {
                haptics.perform(OrbitHapticTier.SELECTION)
                onDismiss()
            }

            is AutomationRoute.EditSchedule -> {
                navigateTo(
                    AutomationRoute.Detail(
                        hostId = current.hostId,
                        kind = AutomationKind.SCHEDULE,
                        id = current.scheduleId,
                    ),
                    push = false,
                )
            }

            is AutomationRoute.Detail,
            is AutomationRoute.Create,
            -> {
                navigateTo(AutomationRoute.ListScreen, push = false)
            }
        }
    }

    BackHandler(enabled = true) {
        handleBack()
    }

    Surface(
        modifier = Modifier.fillMaxSize(),
        color = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        AnimatedContent(
            targetState = route,
            modifier = Modifier.fillMaxSize(),
            transitionSpec = {
                if (reducedMotion) {
                    EnterTransition.None togetherWith ExitTransition.None
                } else if (isPushTransition) {
                    (slideInHorizontally(animationSpec = OrbitMotion.panelSpec(false)) { it } +
                        fadeIn(animationSpec = OrbitMotion.uiSpec(false))) togetherWith
                        (slideOutHorizontally(animationSpec = OrbitMotion.panelSpec(false)) { -it / 4 } +
                            fadeOut(animationSpec = OrbitMotion.exitSpec(false)))
                } else {
                    (slideInHorizontally(animationSpec = OrbitMotion.panelSpec(false)) { -it / 4 } +
                        fadeIn(animationSpec = OrbitMotion.uiSpec(false))) togetherWith
                        (slideOutHorizontally(animationSpec = OrbitMotion.panelSpec(false)) { it } +
                            fadeOut(animationSpec = OrbitMotion.exitSpec(false)))
                }
            },
            label = "orbit_automations_nav",
        ) { currentRoute ->
            when (currentRoute) {
                AutomationRoute.ListScreen -> {
                    AutomationsListPage(
                        ui = ui,
                        targetHostId = resolvedHostId,
                        schedules = schedules,
                        conditionalTimers = conditionalTimers,
                        goalRuns = goalRuns,
                        monitorWatches = monitorWatches,
                        workflowRuns = workflowRuns,
                        selectedFilter = selectedFilter,
                        historyExpanded = historyExpanded,
                        historyLimit = historyLimit,
                        onSelectHost = { hostId ->
                            haptics.perform(OrbitHapticTier.SELECTION)
                            targetHostId = hostId
                        },
                        onSelectFilter = { filter ->
                            if (filter != selectedFilter) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                selectedFilter = filter
                            }
                        },
                        onToggleHistoryExpanded = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            historyExpanded = !historyExpanded
                        },
                        onShowMoreHistory = {
                            haptics.perform(OrbitHapticTier.SELECTION)
                            historyLimit += 10
                        },
                        onRefresh = { performPullRefresh() },
                        onOpenNew = {
                            if (hostStillPaired(resolvedHostId)) {
                                val defaultKind = when (selectedFilter) {
                                    AutomationFilter.GOALS -> AutomationKind.GOAL
                                    AutomationFilter.TIMERS -> AutomationKind.TIMER
                                    AutomationFilter.MONITORS -> AutomationKind.MONITOR
                                    AutomationFilter.WORKFLOWS -> AutomationKind.WORKFLOW
                                    AutomationFilter.ALL, AutomationFilter.SCHEDULES -> AutomationKind.SCHEDULE
                                }
                                navigateTo(AutomationRoute.Create(hostId = resolvedHostId, initialKind = defaultKind))
                            }
                        },
                        onOpenTemplate = { tplTitle, tplCron, tplPrompt ->
                            if (hostStillPaired(resolvedHostId)) {
                                navigateTo(
                                    AutomationRoute.Create(
                                        hostId = resolvedHostId,
                                        initialKind = AutomationKind.SCHEDULE,
                                        prefillName = tplTitle,
                                        prefillCron = tplCron,
                                        prefillPrompt = tplPrompt,
                                    ),
                                )
                            }
                        },
                        onToggleSchedule = { spec, enabled ->
                            if (hostStillPaired(resolvedHostId)) {
                                haptics.perform(OrbitHapticTier.SELECTION)
                                if (enabled) {
                                    onResumeSchedule(resolvedHostId, spec.scheduleId)
                                } else {
                                    onPauseSchedule(resolvedHostId, spec.scheduleId)
                                }
                            }
                        },
                        onOpenDetail = { kind, id ->
                            if (hostStillPaired(resolvedHostId)) {
                                navigateTo(AutomationRoute.Detail(hostId = resolvedHostId, kind = kind, id = id))
                            }
                        },
                        onBack = { handleBack() },
                    )
                }

                is AutomationRoute.Detail -> {
                    val routeHostId = currentRoute.hostId
                    val routeDetail = ui.detailForHost(routeHostId)
                    AutomationDetailPage(
                        targetKind = currentRoute.kind,
                        targetId = currentRoute.id,
                        hostId = routeHostId,
                        schedules = routeDetail?.schedules.orEmpty(),
                        scheduleRunsById = scheduleRunsById,
                        conditionalTimers = routeDetail?.conditionalTimers.orEmpty(),
                        goalRuns = routeDetail?.goalRuns.orEmpty(),
                        monitorWatches = routeDetail?.monitorWatches.orEmpty(),
                        workflowRuns = routeDetail?.workflowRuns.orEmpty(),
                        onRefresh = {
                            if (hostStillPaired(routeHostId)) {
                                store.runScopedCoreRpc(
                                    hostId = routeHostId,
                                    fallbackError = "Failed to refresh automations",
                                ) { core, hid ->
                                    runCatching { core.refreshHost(hid) }
                                    runCatching { core.listConditionalTimers(hid, null, true) }
                                    runCatching { core.listGoalRuns(hid, null) }
                                    runCatching { core.listMonitorWatches(hid, null) }
                                    runCatching { core.listWorkflowRuns(hid, true) }
                                }
                                onRefreshAll(routeHostId)
                                if (currentRoute.kind == AutomationKind.SCHEDULE) {
                                    onFetchScheduleRuns(routeHostId, currentRoute.id)
                                }
                            }
                        },
                        onFetchScheduleRuns = { schedId ->
                            if (hostStillPaired(routeHostId)) onFetchScheduleRuns(routeHostId, schedId)
                        },
                        onPauseSchedule = { schedId ->
                            if (hostStillPaired(routeHostId)) onPauseSchedule(routeHostId, schedId)
                        },
                        onResumeSchedule = { schedId ->
                            if (hostStillPaired(routeHostId)) onResumeSchedule(routeHostId, schedId)
                        },
                        onRunScheduleOnce = { schedId ->
                            if (hostStillPaired(routeHostId)) onRunScheduleOnce(routeHostId, schedId)
                        },
                        onEditSchedule = { schedId ->
                            if (hostStillPaired(routeHostId)) {
                                navigateTo(AutomationRoute.EditSchedule(hostId = routeHostId, scheduleId = schedId))
                            }
                        },
                        onDeleteSchedule = { schedId ->
                            if (hostStillPaired(routeHostId)) onDeleteSchedule(routeHostId, schedId)
                            navigateTo(AutomationRoute.ListScreen, push = false)
                        },
                        onControlGoal = { goalId, action ->
                            if (hostStillPaired(routeHostId)) onControlGoal(routeHostId, goalId, action)
                        },
                        onFireTimerNow = { timerId ->
                            if (hostStillPaired(routeHostId)) onFireTimerNow(routeHostId, timerId)
                        },
                        onCancelTimer = { timerId ->
                            if (hostStillPaired(routeHostId)) onCancelTimer(routeHostId, timerId)
                        },
                        onStopMonitor = { monitorId ->
                            if (hostStillPaired(routeHostId)) onStopMonitor(routeHostId, monitorId)
                        },
                        onCancelWorkflow = { runId ->
                            if (hostStillPaired(routeHostId)) onCancelWorkflow(routeHostId, runId)
                        },
                        onBack = { handleBack() },
                    )
                }

                is AutomationRoute.Create -> {
                    val routeHostId = currentRoute.hostId
                    val routeCwd = cwdForHost(routeHostId)
                    AutomationCreatePage(
                        ui = ui,
                        store = store,
                        targetHostId = routeHostId,
                        initialKind = currentRoute.initialKind,
                        prefillName = currentRoute.prefillName,
                        prefillCron = currentRoute.prefillCron,
                        prefillPrompt = currentRoute.prefillPrompt,
                        activeCwd = routeCwd,
                        defaultProvider = defaultProvider,
                        onCreateSchedule = { name, cron, prompt, worktree, archive ->
                            if (hostStillPaired(routeHostId)) {
                                onCreateSchedule(
                                    routeHostId,
                                    name,
                                    cron,
                                    prompt,
                                    routeCwd,
                                    defaultProvider,
                                    ui.composer.mode,
                                    worktree,
                                    archive,
                                )
                            }
                            navigateTo(AutomationRoute.ListScreen, push = false)
                        },
                        onCreatedOther = {
                            if (hostStillPaired(routeHostId)) onRefreshAll(routeHostId)
                            navigateTo(AutomationRoute.ListScreen, push = false)
                        },
                        onBack = { handleBack() },
                    )
                }

                is AutomationRoute.EditSchedule -> {
                    val routeHostId = currentRoute.hostId
                    val routeSchedules = ui.detailForHost(routeHostId)?.schedules.orEmpty()
                    val spec = routeSchedules.firstOrNull { it.scheduleId == currentRoute.scheduleId }
                    AutomationEditSchedulePage(
                        store = store,
                        hostId = routeHostId.takeIf { hostStillPaired(it) },
                        schedule = spec,
                        onSaved = {
                            if (hostStillPaired(routeHostId)) {
                                onRefreshAll(routeHostId)
                                navigateTo(
                                    AutomationRoute.Detail(
                                        hostId = routeHostId,
                                        kind = AutomationKind.SCHEDULE,
                                        id = currentRoute.scheduleId,
                                    ),
                                    push = false,
                                )
                            } else {
                                navigateTo(AutomationRoute.ListScreen, push = false)
                            }
                        },
                        onBack = { handleBack() },
                    )
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// List Screen (Minimalist Header, 6 Filter Pills, Calm Summary, Active + History)
// ---------------------------------------------------------------------------

@Composable
private fun AutomationsListPage(
    ui: OrbitUiState,
    targetHostId: String,
    schedules: List<FfiScheduleSpec>,
    conditionalTimers: List<FfiConditionalTimerRecord>,
    goalRuns: List<FfiGoalRunRecord>,
    monitorWatches: List<FfiMonitorWatchRecord>,
    workflowRuns: List<FfiWorkflowRunRecord>,
    selectedFilter: AutomationFilter,
    historyExpanded: Boolean,
    historyLimit: Int,
    onSelectHost: (String) -> Unit,
    onSelectFilter: (AutomationFilter) -> Unit,
    onToggleHistoryExpanded: () -> Unit,
    onShowMoreHistory: () -> Unit,
    onRefresh: suspend () -> Unit,
    onOpenNew: () -> Unit,
    onOpenTemplate: (title: String, cron: String, prompt: String) -> Unit,
    onToggleSchedule: (FfiScheduleSpec, Boolean) -> Unit,
    onOpenDetail: (AutomationKind, String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current

    val activeGoalsCount = remember(goalRuns) { goalRuns.count { isGoalActive(it.status) } }
    val activeTimersCount = remember(conditionalTimers) { conditionalTimers.count { it.state == FfiConditionalTimerState.ARMED } }
    val activeMonitorsCount = remember(monitorWatches) { monitorWatches.count { isMonitorActive(it.status) } }
    val activeWorkflowsCount = remember(workflowRuns) { workflowRuns.count { isWorkflowActive(it.status) } }
    val activeSchedulesCount = remember(schedules) { schedules.count { it.status == FfiScheduleStatus.ACTIVE } }
    val activeRunsCount = activeGoalsCount + activeTimersCount + activeMonitorsCount + activeWorkflowsCount

    val calmSummary = when {
        activeRunsCount > 0 && activeSchedulesCount > 0 ->
            stringResource(R.string.w2_auto_summary_active_scheduled, activeRunsCount, activeSchedulesCount)

        activeRunsCount > 0 ->
            stringResource(R.string.w2_auto_summary_active, activeRunsCount)

        activeSchedulesCount > 0 ->
            stringResource(R.string.w2_auto_summary_scheduled, activeSchedulesCount)

        else ->
            stringResource(R.string.w2_auto_summary_all_quiet)
    }

    val (activeItems, historyItems) = remember(
        schedules,
        goalRuns,
        conditionalTimers,
        monitorWatches,
        workflowRuns,
        selectedFilter,
    ) {
        val active = mutableListOf<AutomationListEntry>()
        val history = mutableListOf<AutomationListEntry>()

        if (selectedFilter == AutomationFilter.ALL || selectedFilter == AutomationFilter.GOALS) {
            goalRuns.forEach { goal ->
                val ts = goal.updatedAtMs.toLong()
                if (isGoalActive(goal.status)) {
                    active.add(AutomationListEntry.GoalEntry(goal, sortActiveRank = 0, sortTimestampMs = ts))
                } else {
                    history.add(AutomationListEntry.GoalEntry(goal, sortActiveRank = 5, sortTimestampMs = ts))
                }
            }
        }
        if (selectedFilter == AutomationFilter.ALL || selectedFilter == AutomationFilter.TIMERS) {
            conditionalTimers.forEach { timer ->
                val ts = (timer.resolvedAtMs ?: timer.createdAtMs).toLong()
                if (timer.state == FfiConditionalTimerState.ARMED) {
                    active.add(AutomationListEntry.TimerEntry(timer, sortActiveRank = 0, sortTimestampMs = timer.createdAtMs.toLong()))
                } else {
                    history.add(AutomationListEntry.TimerEntry(timer, sortActiveRank = 5, sortTimestampMs = ts))
                }
            }
        }
        if (selectedFilter == AutomationFilter.ALL || selectedFilter == AutomationFilter.MONITORS) {
            monitorWatches.forEach { monitor ->
                val ts = (monitor.lastTriggeredAtMs ?: monitor.createdAtMs).toLong()
                if (isMonitorActive(monitor.status)) {
                    active.add(AutomationListEntry.MonitorEntry(monitor, sortActiveRank = 0, sortTimestampMs = ts))
                } else {
                    history.add(AutomationListEntry.MonitorEntry(monitor, sortActiveRank = 5, sortTimestampMs = ts))
                }
            }
        }
        if (selectedFilter == AutomationFilter.ALL || selectedFilter == AutomationFilter.WORKFLOWS) {
            workflowRuns.forEach { wf ->
                val ts = wf.updatedAtMs.toLong()
                if (isWorkflowActive(wf.status)) {
                    active.add(AutomationListEntry.WorkflowEntry(wf, sortActiveRank = 0, sortTimestampMs = ts))
                } else {
                    history.add(AutomationListEntry.WorkflowEntry(wf, sortActiveRank = 5, sortTimestampMs = ts))
                }
            }
        }
        if (selectedFilter == AutomationFilter.ALL || selectedFilter == AutomationFilter.SCHEDULES) {
            schedules.forEach { sched ->
                val ts = parseIsoTimestampMs(sched.lastRunAtRfc3339 ?: sched.nextRunAtRfc3339)
                when (sched.status) {
                    FfiScheduleStatus.ACTIVE -> {
                        active.add(AutomationListEntry.ScheduleEntry(sched, sortActiveRank = 1, sortTimestampMs = ts))
                    }

                    FfiScheduleStatus.PAUSED -> {
                        active.add(AutomationListEntry.ScheduleEntry(sched, sortActiveRank = 2, sortTimestampMs = ts))
                    }

                    FfiScheduleStatus.COMPLETED -> {
                        history.add(AutomationListEntry.ScheduleEntry(sched, sortActiveRank = 5, sortTimestampMs = ts))
                    }
                }
            }
        }

        val sortedActive = active
            .distinctBy { it.key }
            .sortedWith(
                compareBy<AutomationListEntry> { it.sortActiveRank }
                    .thenByDescending { it.sortTimestampMs },
            )
        val sortedHistory = history
            .distinctBy { it.key }
            .sortedByDescending { it.sortTimestampMs }
        sortedActive to sortedHistory
    }

    val compactHostLabels = remember(ui.hosts) {
        ui.hosts.associate { host -> host.hostId to formatCompactHostCardLabel(host, ui.hosts) }
    }
    val visibleHistory = remember(historyItems, historyLimit) {
        historyItems.take(historyLimit)
    }
    val maxArmedFireAtMs = remember(activeItems) {
        activeItems.mapNotNull { entry ->
            (entry as? AutomationListEntry.TimerEntry)
                ?.timer
                ?.takeIf { it.state == FfiConditionalTimerState.ARMED }
                ?.fireAtMs
                ?.coerceAtMost(Long.MAX_VALUE.toULong())
                ?.toLong()
        }.maxOrNull()
    }
    val sharedTimerNowMs = rememberLifecycleAwareCountdownNowMs(maxArmedFireAtMs)

    val totalCountAll = schedules.size + goalRuns.size + conditionalTimers.size + monitorWatches.size + workflowRuns.size

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas),
    ) {
        // Simplified Header (H-50): Back + Automations + New capsule CTA ONLY (NO manual Refresh button!)
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_auto_title),
            onBack = onBack,
            backContentDescription = stringResource(R.string.w2_settings_close),
            trailing = {
                val canCreate = targetHostId.isNotBlank()
                AutomationPillHitBox(
                    onClick = onOpenNew,
                    enabled = canCreate,
                    backgroundColor = if (canCreate) colors.primary else colors.subtleFill,
                    horizontalPadding = 14.dp,
                ) {
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.Plus,
                        contentDescription = null,
                        tint = if (canCreate) colors.onPrimary else colors.fgMuted,
                        size = 14.dp,
                    )
                    Text(
                        text = stringResource(R.string.w2_auto_new),
                        style = typography.metaSemiBold,
                        color = if (canCreate) colors.onPrimary else colors.fgMuted,
                        maxLines = 1,
                    )
                }
            },
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "automations:$targetHostId",
            onRefresh = onRefresh,
            minSettleMs = 200L,
            maxWaitMs = 10_000L,
            modifier = Modifier.weight(1f),
        ) {
            LazyColumn(
                modifier = Modifier
                    .fillMaxSize()
                    .navigationBarsPadding(),
                contentPadding = PaddingValues(
                    start = OrbitSpacing.lg,
                    end = OrbitSpacing.lg,
                    top = OrbitSpacing.xs,
                    bottom = OrbitSpacing.xxl,
                ),
                verticalArrangement = Arrangement.Top,
            ) {
                // Multi-host selector strip when multiple hosts are paired
                if (ui.hosts.size > 1) {
                    item(key = "auto_host_switcher", contentType = "host_switcher") {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                        ) {
                            ui.hosts.forEach { host ->
                                val selected = host.hostId == targetHostId
                                val hostLabel = compactHostLabels[host.hostId]
                                    ?: formatCompactHostCardLabel(host, ui.hosts)
                                AutomationPillHitBox(
                                    onClick = { onSelectHost(host.hostId) },
                                    selected = selected,
                                    backgroundColor = if (selected) colors.primary else colors.elevated,
                                    borderColor = if (selected) null else colors.hairline,
                                    visualMinHeight = 32.dp,
                                    contentSpacing = 6.dp,
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .size(6.dp)
                                            .clip(CircleShape)
                                            .background(hostConnectionDotColor(host.connectionState, colors)),
                                    )
                                    Text(
                                        text = hostLabel,
                                        style = typography.metaMedium,
                                        color = if (selected) colors.onPrimary else colors.fgSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.MiddleEllipsis,
                                        modifier = Modifier.widthIn(max = 180.dp),
                                    )
                                }
                            }
                        }
                    }
                }

                // 6 Filter Pills (H-49) — single horizontal row, NO Hooks/Guardian tab!
                item(key = "auto_filter_pills", contentType = "filter_pills") {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                    ) {
                        AutomationFilter.entries.forEach { filter ->
                            val selected = filter == selectedFilter
                            val count = when (filter) {
                                AutomationFilter.ALL -> activeRunsCount + activeSchedulesCount
                                AutomationFilter.SCHEDULES -> schedules.size
                                AutomationFilter.GOALS -> goalRuns.size
                                AutomationFilter.TIMERS -> conditionalTimers.size
                                AutomationFilter.MONITORS -> monitorWatches.size
                                AutomationFilter.WORKFLOWS -> workflowRuns.size
                            }
                            AutomationPillHitBox(
                                onClick = { onSelectFilter(filter) },
                                selected = selected,
                                backgroundColor = if (selected) colors.primary else colors.elevated,
                                borderColor = if (selected) null else colors.hairline,
                                horizontalPadding = 13.dp,
                            ) {
                                Text(
                                    text = stringResource(filter.labelRes),
                                    style = typography.metaSemiBold,
                                    color = if (selected) colors.onPrimary else colors.fgSecondary,
                                    maxLines = 1,
                                )
                                if (filter != AutomationFilter.ALL && count > 0) {
                                    Text(
                                        text = count.toString(),
                                        style = typography.code,
                                        color = if (selected) colors.onPrimary.copy(alpha = 0.78f) else colors.fgMuted,
                                    )
                                }
                            }
                        }
                    }
                }

                // Calm status summary line
                item(key = "auto_calm_summary", contentType = "calm_summary") {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .semantics(mergeDescendants = true) {}
                            .padding(horizontal = OrbitSpacing.xs, vertical = OrbitSpacing.xs),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Box(
                            modifier = Modifier
                                .size(6.dp)
                                .clip(CircleShape)
                                .background(
                                    if (activeRunsCount > 0 || activeSchedulesCount > 0) {
                                        colors.directAdded
                                    } else {
                                        colors.fgMuted.copy(alpha = 0.5f)
                                    },
                                ),
                        )
                        Text(
                            text = calmSummary,
                            style = typography.metaMedium,
                            color = colors.fgMuted,
                        )
                    }
                }

                if (targetHostId.isBlank()) {
                    item(key = "auto_no_host", contentType = "message_card") {
                        Box(modifier = Modifier.padding(top = OrbitSpacing.sm)) {
                            OrbitSettingsMessageCard(text = stringResource(R.string.w2_settings_no_host_selected))
                        }
                    }
                    return@LazyColumn
                }

                // Section 1: Active Virtualized Grouped Inset Card
                if (activeItems.isNotEmpty()) {
                    item(key = "auto_active_header", contentType = "section_header") {
                        OrbitGroupedSectionHeader(
                            title = stringResource(R.string.w2_auto_section_active),
                            modifier = Modifier.padding(top = OrbitSpacing.sm),
                        )
                    }
                    itemsIndexed(
                        items = activeItems,
                        key = { _, entry -> "active:${entry.key}" },
                        contentType = { _, entry -> "entry_${entry.kind.name}" },
                    ) { idx, entry ->
                        OrbitSegmentedCardSlot(
                            isFirst = idx == 0,
                            isLast = idx == activeItems.lastIndex,
                            dividerStartPadding = OrbitSpacing.lg,
                            dividerEndPadding = OrbitSpacing.lg,
                        ) {
                            AutomationEntryRow(
                                entry = entry,
                                sharedTimerNowMs = sharedTimerNowMs,
                                onToggleSchedule = onToggleSchedule,
                                onClick = { onOpenDetail(entry.kind, entry.entityId()) },
                            )
                        }
                    }
                }

                // Section 2: Collapsible History Virtualized Grouped Inset Card
                if (historyItems.isNotEmpty()) {
                    val remaining = (historyItems.size - visibleHistory.size).coerceAtLeast(0)
                    item(key = "auto_history_header", contentType = "section_header") {
                        OrbitGroupedSectionHeader(
                            title = stringResource(R.string.w2_auto_section_history),
                            modifier = Modifier.padding(top = OrbitSpacing.md),
                        )
                    }
                    item(key = "auto_history_toggle", contentType = "history_toggle") {
                        val showsChildren = historyExpanded && visibleHistory.isNotEmpty()
                        OrbitSegmentedCardSlot(
                            isFirst = true,
                            isLast = !showsChildren,
                            showBottomDivider = showsChildren,
                            dividerStartPadding = OrbitSpacing.lg,
                            dividerEndPadding = OrbitSpacing.lg,
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = OrbitSpacing.touchTarget)
                                    .semantics(mergeDescendants = true) {}
                                    .clickable(role = Role.Button, onClick = onToggleHistoryExpanded)
                                    .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                Text(
                                    text = stringResource(R.string.w2_auto_history_count, historyItems.size),
                                    style = typography.subheadTabular,
                                    color = colors.fgPrimary,
                                    modifier = Modifier.weight(1f),
                                )
                                OrbitLucideIcon(
                                    iconRes = if (historyExpanded) {
                                        OrbitLucideIcons.ChevronUp
                                    } else {
                                        OrbitLucideIcons.ChevronDown
                                    },
                                    contentDescription = null,
                                    tint = colors.fgMuted,
                                    size = 16.dp,
                                )
                            }
                        }
                    }
                    if (historyExpanded) {
                        itemsIndexed(
                            items = visibleHistory,
                            key = { _, entry -> "history:${entry.key}" },
                            contentType = { _, entry -> "entry_${entry.kind.name}" },
                        ) { idx, entry ->
                            val isLastSlot = remaining == 0 && idx == visibleHistory.lastIndex
                            OrbitSegmentedCardSlot(
                                isFirst = false,
                                isLast = isLastSlot,
                                showBottomDivider = !isLastSlot,
                                dividerStartPadding = OrbitSpacing.lg,
                                dividerEndPadding = OrbitSpacing.lg,
                            ) {
                                AutomationEntryRow(
                                    entry = entry,
                                    sharedTimerNowMs = sharedTimerNowMs,
                                    onToggleSchedule = onToggleSchedule,
                                    onClick = { onOpenDetail(entry.kind, entry.entityId()) },
                                )
                            }
                        }
                        if (remaining > 0) {
                            item(key = "auto_history_more", contentType = "history_more") {
                                OrbitSegmentedCardSlot(
                                    isFirst = false,
                                    isLast = true,
                                    showBottomDivider = false,
                                ) {
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .heightIn(min = OrbitSpacing.touchTarget)
                                            .clickable(role = Role.Button, onClick = onShowMoreHistory)
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        Text(
                                            text = stringResource(R.string.w2_auto_show_more_history, remaining),
                                            style = typography.metaSemiBold,
                                            color = colors.info,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                // Empty State when current filter has zero active & history items
                if (activeItems.isEmpty() && historyItems.isEmpty()) {
                    item(key = "auto_empty", contentType = "empty_card") {
                        Box(modifier = Modifier.padding(top = OrbitSpacing.sm)) {
                            OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.xl)) {
                                Column(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalAlignment = Alignment.CenterHorizontally,
                                    verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    OrbitLucideIcon(
                                        iconRes = OrbitLucideIcons.Sparkles,
                                        contentDescription = null,
                                        tint = colors.fgMuted,
                                        size = 24.dp,
                                    )
                                    Text(
                                        text = stringResource(
                                            if (totalCountAll == 0) {
                                                R.string.w2_auto_empty_title
                                            } else {
                                                R.string.w2_auto_empty_filter_title
                                            },
                                        ),
                                        style = typography.bodySemiBold,
                                        color = colors.fgPrimary,
                                    )
                                    Text(
                                        text = stringResource(
                                            if (totalCountAll == 0) {
                                                R.string.w2_auto_empty_subtitle
                                            } else {
                                                R.string.w2_auto_empty_filter_subtitle
                                            },
                                        ),
                                        style = typography.meta,
                                        color = colors.fgSecondary,
                                        textAlign = TextAlign.Center,
                                    )
                                }
                            }
                        }
                    }
                }

                // Quick-Start Templates (shown on All/Schedules when no schedules exist yet)
                if ((selectedFilter == AutomationFilter.ALL || selectedFilter == AutomationFilter.SCHEDULES) &&
                    schedules.isEmpty()
                ) {
                    item(key = "auto_templates", contentType = "templates") {
                        Column(modifier = Modifier.padding(top = OrbitSpacing.md)) {
                            OrbitGroupedSectionHeader(title = stringResource(R.string.w2_auto_section_templates))
                            OrbitGroupedInsetCard {
                                AUTOMATION_TEMPLATES.forEachIndexed { idx, tpl ->
                                    if (idx > 0) OrbitSettingsInsetDivider()
                                    val title = stringResource(tpl.titleRes)
                                    val desc = stringResource(tpl.descRes)
                                    val prompt = context.getString(tpl.promptRes)
                                    val subtitle = remember(tpl.cronExpr, desc, context) {
                                        listOf(formatCronHuman(tpl.cronExpr, context), desc)
                                            .filter { it.isNotBlank() }
                                            .joinToString(" · ")
                                    }
                                    OrbitSettingsNavRow(
                                        iconRes = tpl.iconRes,
                                        title = title,
                                        subtitle = subtitle,
                                        onClick = { onOpenTemplate(title, tpl.cronExpr, prompt) },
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

// ---------------------------------------------------------------------------
// Unified Row Renderer (Strictly Isolated Trailing Switch for Schedules)
// ---------------------------------------------------------------------------

@Composable
private fun AutomationEntryRow(
    entry: AutomationListEntry,
    sharedTimerNowMs: State<Long>?,
    onToggleSchedule: (FfiScheduleSpec, Boolean) -> Unit,
    onClick: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current

    when (entry) {
        is AutomationListEntry.ScheduleEntry -> {
            val spec = entry.spec
            val isActive = spec.status == FfiScheduleStatus.ACTIVE
            val isCompleted = spec.status == FfiScheduleStatus.COMPLETED
            val cadence = remember(spec.cronExpr, context) { formatCronHuman(spec.cronExpr, context) }
            val runMeta = stringResource(R.string.w2_auto_run_count_meta, spec.runCount.toInt())
            val subtitle = remember(cadence, runMeta) {
                listOf(cadence, runMeta).filter { it.isNotBlank() }.joinToString(" · ")
            }

            if (isCompleted) {
                // Unified single full-width clickable row for completed schedules (no split ripple).
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 58.dp)
                        .semantics(mergeDescendants = true) {}
                        .clickable(role = Role.Button, onClick = onClick)
                        .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                ) {
                    Box(
                        modifier = Modifier.size(22.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Clock,
                            contentDescription = null,
                            tint = colors.fgMuted,
                            size = 17.dp,
                        )
                    }
                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        Text(
                            text = spec.name,
                            style = typography.subheadMedium,
                            color = colors.fgMuted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        Text(
                            text = subtitle,
                            style = typography.meta,
                            color = colors.fgMuted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    OrbitSettingsBadgePill(
                        label = stringResource(R.string.w2_auto_status_completed),
                        color = colors.fgMuted,
                        backgroundColor = colors.subtleFill,
                    )
                    OrbitLucideIcon(
                        iconRes = OrbitLucideIcons.ChevronRight,
                        contentDescription = null,
                        tint = colors.fgMuted,
                        size = 14.dp,
                    )
                }
            } else {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 58.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    // Row body tap opens detail — strictly separated from trailing Switch!
                    Row(
                        modifier = Modifier
                            .weight(1f)
                            .semantics(mergeDescendants = true) {}
                            .clickable(role = Role.Button, onClick = onClick)
                            .padding(start = OrbitSpacing.lg, top = 12.dp, bottom = 12.dp, end = OrbitSpacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                    ) {
                        Box(
                            modifier = Modifier.size(22.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.Clock,
                                contentDescription = null,
                                tint = if (isActive) colors.fgPrimary else colors.fgMuted,
                                size = 17.dp,
                            )
                        }
                        Column(
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(2.dp),
                        ) {
                            Text(
                                text = spec.name,
                                style = typography.subheadMedium,
                                color = colors.fgPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Text(
                                text = subtitle,
                                style = typography.meta,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    // Trailing Switch strictly isolated outside clickable body
                    Box(modifier = Modifier.padding(end = OrbitSpacing.lg)) {
                        Switch(
                            checked = isActive,
                            onCheckedChange = { next -> onToggleSchedule(spec, next) },
                            colors = orbitSwitchColors(),
                            modifier = Modifier.semantics { contentDescription = spec.name },
                        )
                    }
                }
            }
        }

        is AutomationListEntry.GoalEntry -> {
            val goal = entry.goal
            val (statusLabel, statusColor) = goalStatusBadge(goal.status)
            val passedCount = remember(goal.criteria) { goal.criteria.count { it.passed } }
            val subText = if (goal.criteria.isNotEmpty()) {
                "${goal.currentIteration.toInt()}/${goal.maxIterations.toInt()} · " +
                    stringResource(R.string.w2_auto_criteria_progress, passedCount, goal.criteria.size)
            } else {
                "${goal.currentIteration.toInt()}/${goal.maxIterations.toInt()}"
            }
            OrbitSettingsNavRow(
                iconRes = OrbitLucideIcons.Target,
                title = goal.objective,
                subtitle = subText,
                onClick = onClick,
                trailing = { OrbitSettingsBadgePill(label = statusLabel, color = statusColor) },
            )
        }

        is AutomationListEntry.TimerEntry -> {
            val timer = entry.timer
            val (statusLabel, statusColor) = timerStateBadge(timer.state)
            OrbitSettingsNavRow(
                iconRes = OrbitLucideIcons.Timer,
                title = timer.prompt,
                subtitle = timer.conditionLabel.ifBlank { "${timer.durationSeconds}s" },
                onClick = onClick,
                trailing = {
                    if (timer.state == FfiConditionalTimerState.ARMED) {
                        TimerCountdownBadge(
                            fireAtMs = timer.fireAtMs,
                            sharedNowMsState = sharedTimerNowMs,
                        )
                    } else {
                        OrbitSettingsBadgePill(label = statusLabel, color = statusColor)
                    }
                },
            )
        }

        is AutomationListEntry.MonitorEntry -> {
            val monitor = entry.monitor
            val (statusLabel, statusColor) = monitorStatusBadge(monitor.status)
            val matches = stringResource(R.string.w2_auto_matches_count, monitor.matchCount.toLong())
            val summary = remember(monitor.kind, matches) {
                listOf(monitorKindSummary(monitor.kind), matches)
                    .filter { it.isNotBlank() }
                    .joinToString(" · ")
            }
            OrbitSettingsNavRow(
                iconRes = monitorKindIcon(monitor.kind),
                title = monitor.name,
                subtitle = summary,
                onClick = onClick,
                trailing = { OrbitSettingsBadgePill(label = statusLabel, color = statusColor) },
            )
        }

        is AutomationListEntry.WorkflowEntry -> {
            val wf = entry.workflow
            val (statusLabel, statusColor) = workflowStatusBadge(wf.status)
            val doneSteps = remember(wf.steps) {
                wf.steps.count { it.status == FfiWorkflowStepStatus.SUCCEEDED }
            }
            val progress = stringResource(R.string.w2_auto_steps_progress, doneSteps, wf.steps.size)
            OrbitSettingsNavRow(
                iconRes = OrbitLucideIcons.Workflow,
                title = wf.name,
                subtitle = "${workflowKindLabel(wf.kind)} · $progress",
                onClick = onClick,
                trailing = { OrbitSettingsBadgePill(label = statusLabel, color = statusColor) },
            )
        }
    }
}

/**
 * Shared lifecycle-aware 1Hz epoch ticker aligned to the target second boundary.
 * Pauses automatically below `Lifecycle.State.STARTED` and terminates once `now >= maxFireAtMs`.
 * Returns `State<Long>` by reference so only leaf `TimerCountdownBadge` composables recompose.
 */
@Composable
private fun rememberLifecycleAwareCountdownNowMs(maxFireAtMs: Long?): State<Long> {
    val lifecycleOwner = LocalLifecycleOwner.current
    val nowMs = remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(lifecycleOwner, maxFireAtMs) {
        val target = maxFireAtMs ?: return@LaunchedEffect
        lifecycleOwner.lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            while (true) {
                val current = System.currentTimeMillis()
                nowMs.longValue = current
                if (current >= target) break
                val rem = (target - current) % 1_000L
                delay(if (rem == 0L) 1_000L else rem)
            }
        }
    }
    return nowMs
}

/**
 * Isolated 1Hz leaf countdown composable (reads `State<Long>` lazily with ceiling seconds and
 * tabular numerals) so parent `LazyColumn` does not recompose every second.
 */
@Composable
private fun TimerCountdownBadge(
    fireAtMs: ULong,
    sharedNowMsState: State<Long>? = null,
) {
    val colors = OrbitTheme.colors
    val targetMs = fireAtMs.coerceAtMost(Long.MAX_VALUE.toULong()).toLong()
    val ownedNowMsState = rememberLifecycleAwareCountdownNowMs(
        maxFireAtMs = if (sharedNowMsState == null) targetMs else null,
    )
    val nowMs = (sharedNowMsState ?: ownedNowMsState).value
    val remainingMs = (targetMs - nowMs).coerceAtLeast(0L)
    val remainingSecs = (remainingMs / 1_000L) + if (remainingMs % 1_000L > 0L) 1L else 0L
    OrbitSettingsBadgePill(
        label = formatCountdownSeconds(remainingSecs),
        color = colors.info,
    )
}

// ---------------------------------------------------------------------------
// In-Page Detail Screen for All 5 Automation Types
// ---------------------------------------------------------------------------

@Composable
private fun AutomationDetailPage(
    targetKind: AutomationKind,
    targetId: String,
    hostId: String,
    schedules: List<FfiScheduleSpec>,
    scheduleRunsById: Map<String, List<FfiScheduleRunRecord>>,
    conditionalTimers: List<FfiConditionalTimerRecord>,
    goalRuns: List<FfiGoalRunRecord>,
    monitorWatches: List<FfiMonitorWatchRecord>,
    workflowRuns: List<FfiWorkflowRunRecord>,
    onRefresh: suspend () -> Unit,
    onFetchScheduleRuns: (String) -> Unit,
    onPauseSchedule: (String) -> Unit,
    onResumeSchedule: (String) -> Unit,
    onRunScheduleOnce: (String) -> Unit,
    onEditSchedule: (String) -> Unit,
    onDeleteSchedule: (String) -> Unit,
    onControlGoal: (String, FfiGoalControlAction) -> Unit,
    onFireTimerNow: (String) -> Unit,
    onCancelTimer: (String) -> Unit,
    onStopMonitor: (String) -> Unit,
    onCancelWorkflow: (String) -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = rememberOrbitHaptics()
    var confirmDeleteSchedule by remember { mutableStateOf<FfiScheduleSpec?>(null) }

    LaunchedEffect(hostId, targetKind, targetId) {
        if (targetKind == AutomationKind.SCHEDULE) {
            onFetchScheduleRuns(targetId)
        }
    }

    confirmDeleteSchedule?.let { sched ->
        AlertDialog(
            onDismissRequest = { confirmDeleteSchedule = null },
            containerColor = colors.surfaceOverlay,
            title = {
                Text(
                    text = stringResource(R.string.w2_auto_delete_schedule_title),
                    style = typography.title,
                    color = colors.fgPrimary,
                )
            },
            text = {
                Text(
                    text = stringResource(R.string.w2_auto_delete_schedule_msg, sched.name),
                    style = typography.subhead,
                    color = colors.fgSecondary,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        confirmDeleteSchedule = null
                        haptics.perform(OrbitHapticTier.WARNING)
                        onDeleteSchedule(sched.scheduleId)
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
                TextButton(onClick = { confirmDeleteSchedule = null }) {
                    Text(
                        text = stringResource(R.string.w2_settings_action_cancel),
                        color = colors.fgSecondary,
                    )
                }
            },
        )
    }

    val schedule = remember(schedules, targetKind, targetId) {
        if (targetKind == AutomationKind.SCHEDULE) schedules.firstOrNull { it.scheduleId == targetId } else null
    }
    val goal = remember(goalRuns, targetKind, targetId) {
        if (targetKind == AutomationKind.GOAL) goalRuns.firstOrNull { it.goalId == targetId } else null
    }
    val timer = remember(conditionalTimers, targetKind, targetId) {
        if (targetKind == AutomationKind.TIMER) conditionalTimers.firstOrNull { it.timerId == targetId } else null
    }
    val monitor = remember(monitorWatches, targetKind, targetId) {
        if (targetKind == AutomationKind.MONITOR) monitorWatches.firstOrNull { it.monitorId == targetId } else null
    }
    val workflow = remember(workflowRuns, targetKind, targetId) {
        if (targetKind == AutomationKind.WORKFLOW) workflowRuns.firstOrNull { it.runId == targetId } else null
    }

    val title = when (targetKind) {
        AutomationKind.SCHEDULE -> schedule?.name ?: stringResource(R.string.w2_auto_detail_schedule)
        AutomationKind.GOAL -> stringResource(R.string.w2_auto_detail_goal)
        AutomationKind.TIMER -> stringResource(R.string.w2_auto_detail_timer)
        AutomationKind.MONITOR -> monitor?.name ?: stringResource(R.string.w2_auto_detail_monitor)
        AutomationKind.WORKFLOW -> workflow?.name ?: stringResource(R.string.w2_auto_detail_workflow)
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas),
    ) {
        OrbitSettingsTopBar(
            title = title,
            onBack = onBack,
            trailing = if (schedule != null) {
                {
                    AutomationPillHitBox(
                        onClick = { onEditSchedule(schedule.scheduleId) },
                        backgroundColor = colors.elevated,
                        borderColor = colors.hairline,
                    ) {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.Pencil,
                            contentDescription = null,
                            tint = colors.fgPrimary,
                            size = 13.dp,
                        )
                        Text(
                            text = stringResource(R.string.w2_auto_edit),
                            style = typography.metaSemiBold,
                            color = colors.fgPrimary,
                            maxLines = 1,
                        )
                    }
                }
            } else {
                null
            },
        )

        OrbitSettingsPullRefreshContainer(
            scopeKey = "auto-detail:$hostId:${targetKind.name}:$targetId",
            onRefresh = onRefresh,
            minSettleMs = 180L,
            maxWaitMs = 10_000L,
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
                verticalArrangement = Arrangement.Top,
            ) {
                when (targetKind) {
                    AutomationKind.SCHEDULE -> {
                        if (schedule == null) {
                            item(key = "sched_missing") {
                                OrbitSettingsMessageCard(text = stringResource(R.string.w2_auto_empty_filter_title))
                            }
                            return@LazyColumn
                        }
                        val isActive = schedule.status == FfiScheduleStatus.ACTIVE
                        val runs = scheduleRunsById[scheduleRunsCacheKey(hostId, schedule.scheduleId)].orEmpty()

                        item(key = "sched_actions") {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .horizontalScroll(rememberScrollState()),
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                if (schedule.status != FfiScheduleStatus.COMPLETED) {
                                    DetailActionPill(
                                        iconRes = if (isActive) OrbitLucideIcons.Pause else OrbitLucideIcons.Play,
                                        label = stringResource(
                                            if (isActive) R.string.w2_auto_action_pause else R.string.w2_auto_action_resume,
                                        ),
                                        tint = if (isActive) colors.warning else colors.directAdded,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.SELECTION)
                                            if (isActive) {
                                                onPauseSchedule(schedule.scheduleId)
                                            } else {
                                                onResumeSchedule(schedule.scheduleId)
                                            }
                                        },
                                    )
                                }
                                DetailActionPill(
                                    iconRes = OrbitLucideIcons.Play,
                                    label = stringResource(R.string.w2_auto_action_run_now),
                                    tint = colors.primary,
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.ACTION)
                                        onRunScheduleOnce(schedule.scheduleId)
                                    },
                                )
                                DetailActionPill(
                                    iconRes = OrbitLucideIcons.Trash2,
                                    label = stringResource(R.string.w2_settings_action_delete),
                                    tint = colors.dangerRemoved,
                                    onClick = { confirmDeleteSchedule = schedule },
                                )
                            }
                        }

                        item(key = "sched_details", contentType = "detail_card") {
                            val (sLabel, sColor) = scheduleStatusBadge(schedule.status)
                            Column(modifier = Modifier.padding(top = OrbitSpacing.sm)) {
                                OrbitGroupedSectionHeader(title = stringResource(R.string.w2_auto_details_section))
                                OrbitGroupedInsetCard {
                                    OrbitSettingsKeyValueRow(
                                        label = stringResource(R.string.w2_auto_detail_schedule),
                                        value = sLabel,
                                        valueColor = sColor,
                                    )
                                    OrbitSettingsCardDivider()
                                    OrbitSettingsKeyValueRow(
                                        label = stringResource(R.string.w2_auto_field_cadence),
                                        value = "${formatCronHuman(schedule.cronExpr, context)} (${schedule.cronExpr})",
                                    )
                                    OrbitSettingsCardDivider()
                                    OrbitSettingsKeyValueRow(
                                        label = stringResource(R.string.w2_auto_run_history_section),
                                        value = stringResource(R.string.w2_auto_run_count_meta, schedule.runCount.toInt()),
                                    )
                                    schedule.cwd?.takeIf { it.isNotBlank() }?.let { dir ->
                                        OrbitSettingsCardDivider()
                                        OrbitSettingsKeyValueRow(
                                            label = automationDetailLabel(AutomationDetailField.WORKSPACE),
                                            value = OrbitFormatters.shortPath(dir),
                                        )
                                    }
                                    schedule.provider?.let { prov ->
                                        OrbitSettingsCardDivider()
                                        OrbitSettingsKeyValueRow(
                                            label = automationDetailLabel(AutomationDetailField.PROVIDER),
                                            value = OrbitFormatters.providerShortLabel(prov),
                                        )
                                    }
                                    schedule.nextRunAtRfc3339?.takeIf { it.isNotBlank() }?.let { nextRun ->
                                        OrbitSettingsCardDivider()
                                        OrbitSettingsKeyValueRow(
                                            label = automationDetailLabel(AutomationDetailField.NEXT),
                                            value = shortRfcTimestamp(nextRun),
                                        )
                                    }
                                }
                            }
                        }

                        item(key = "sched_prompt", contentType = "prompt_card") {
                            Column(modifier = Modifier.padding(top = OrbitSpacing.md)) {
                                OrbitGroupedSectionHeader(title = stringResource(R.string.w2_auto_prompt_section))
                                OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.lg)) {
                                    Text(
                                        text = schedule.prompt,
                                        style = typography.subhead,
                                        color = colors.fgPrimary,
                                    )
                                }
                            }
                        }

                        item(key = "sched_runs_header", contentType = "section_header") {
                            OrbitGroupedSectionHeader(
                                title = stringResource(R.string.w2_auto_run_history_section),
                                modifier = Modifier.padding(top = OrbitSpacing.md),
                            )
                        }
                        if (runs.isEmpty()) {
                            item(key = "sched_runs_empty", contentType = "message_card") {
                                OrbitSettingsMessageCard(text = stringResource(R.string.w2_auto_run_history_empty))
                            }
                        } else {
                            itemsIndexed(
                                items = runs,
                                key = { idx, run -> "run:${run.startedAtRfc3339}::$idx" },
                                contentType = { _, _ -> "schedule_run" },
                            ) { idx, run ->
                                OrbitSegmentedCardSlot(
                                    isFirst = idx == 0,
                                    isLast = idx == runs.lastIndex,
                                    dividerStartPadding = OrbitSpacing.lg,
                                    dividerEndPadding = OrbitSpacing.lg,
                                ) {
                                    ScheduleRunRow(run = run)
                                }
                            }
                        }
                    }

                    AutomationKind.GOAL -> {
                        if (goal == null) {
                            item(key = "goal_missing") {
                                OrbitSettingsMessageCard(text = stringResource(R.string.w2_auto_empty_filter_title))
                            }
                            return@LazyColumn
                        }
                        if (isGoalActive(goal.status)) {
                            item(key = "goal_actions") {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .horizontalScroll(rememberScrollState()),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    if (goal.status == FfiGoalStatus.PAUSED) {
                                        DetailActionPill(
                                            iconRes = OrbitLucideIcons.Play,
                                            label = stringResource(R.string.w2_auto_action_resume),
                                            tint = colors.directAdded,
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.ACTION)
                                                onControlGoal(goal.goalId, FfiGoalControlAction.RESUME)
                                            },
                                        )
                                    } else {
                                        DetailActionPill(
                                            iconRes = OrbitLucideIcons.Pause,
                                            label = stringResource(R.string.w2_auto_action_pause),
                                            tint = colors.warning,
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                onControlGoal(goal.goalId, FfiGoalControlAction.PAUSE)
                                            },
                                        )
                                    }
                                    DetailActionPill(
                                        iconRes = OrbitLucideIcons.CircleCheck,
                                        label = stringResource(R.string.w2_auto_action_verify_now),
                                        tint = colors.info,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.ACTION)
                                            onControlGoal(goal.goalId, FfiGoalControlAction.VERIFY_NOW)
                                        },
                                    )
                                    DetailActionPill(
                                        iconRes = OrbitLucideIcons.Square,
                                        label = stringResource(R.string.w2_auto_action_stop),
                                        tint = colors.dangerRemoved,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.WARNING)
                                            onControlGoal(goal.goalId, FfiGoalControlAction.CANCEL)
                                        },
                                    )
                                }
                            }
                        }

                        item(key = "goal_objective", contentType = "objective_card") {
                            val (gLabel, gColor) = goalStatusBadge(goal.status)
                            Box(modifier = Modifier.padding(top = if (isGoalActive(goal.status)) OrbitSpacing.sm else 0.dp)) {
                                OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.lg)) {
                                    Column(verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm)) {
                                        OrbitSettingsBadgePill(label = gLabel, color = gColor)
                                        Text(
                                            text = goal.objective,
                                            style = typography.bodySemiBold,
                                            color = colors.fgPrimary,
                                        )
                                        goal.pauseReason?.takeIf { it.isNotBlank() }?.let { reason ->
                                            Text(
                                                text = reason,
                                                style = typography.meta,
                                                color = colors.warning,
                                            )
                                        }
                                    }
                                }
                            }
                        }

                        item(key = "goal_meta", contentType = "detail_card") {
                            Box(modifier = Modifier.padding(top = OrbitSpacing.md)) {
                                OrbitGroupedInsetCard {
                                    OrbitSettingsKeyValueRow(
                                        label = stringResource(R.string.w2_auto_field_max_iter),
                                        value = "${goal.currentIteration.toInt()} / ${goal.maxIterations.toInt()}",
                                    )
                                    goal.verifyCommand?.takeIf { it.isNotBlank() }?.let { cmd ->
                                        OrbitSettingsCardDivider()
                                        OrbitSettingsKeyValueRow(
                                            label = stringResource(R.string.w2_auto_field_verify_cmd),
                                            value = cmd,
                                        )
                                    }
                                }
                            }
                        }

                        if (goal.criteria.isNotEmpty()) {
                            item(key = "goal_criteria_header", contentType = "section_header") {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_auto_criteria_section),
                                    modifier = Modifier.padding(top = OrbitSpacing.md),
                                )
                            }
                            itemsIndexed(
                                items = goal.criteria,
                                key = { idx, criterion -> "crit:$idx:${criterion.label}" },
                                contentType = { _, _ -> "goal_criterion" },
                            ) { idx, criterion ->
                                OrbitSegmentedCardSlot(
                                    isFirst = idx == 0,
                                    isLast = idx == goal.criteria.lastIndex,
                                    dividerStartPadding = OrbitSpacing.lg,
                                    dividerEndPadding = OrbitSpacing.lg,
                                ) {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .semantics(mergeDescendants = true) {}
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = if (criterion.passed) {
                                                OrbitLucideIcons.CircleCheck
                                            } else {
                                                OrbitLucideIcons.Circle
                                            },
                                            contentDescription = null,
                                            tint = if (criterion.passed) colors.directAdded else colors.fgMuted,
                                            size = 16.dp,
                                        )
                                        Text(
                                            text = criterion.label,
                                            style = typography.subhead,
                                            color = colors.fgPrimary,
                                            modifier = Modifier.weight(1f),
                                        )
                                    }
                                }
                            }
                        }
                    }

                    AutomationKind.TIMER -> {
                        if (timer == null) {
                            item(key = "timer_missing") {
                                OrbitSettingsMessageCard(text = stringResource(R.string.w2_auto_empty_filter_title))
                            }
                            return@LazyColumn
                        }
                        if (timer.state == FfiConditionalTimerState.ARMED) {
                            item(key = "timer_actions", contentType = "action_strip") {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .horizontalScroll(rememberScrollState()),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                ) {
                                    DetailActionPill(
                                        iconRes = OrbitLucideIcons.Zap,
                                        label = stringResource(R.string.w2_auto_action_fire_now),
                                        tint = colors.primary,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.ACTION)
                                            onFireTimerNow(timer.timerId)
                                        },
                                    )
                                    DetailActionPill(
                                        iconRes = OrbitLucideIcons.Square,
                                        label = stringResource(R.string.w2_auto_action_cancel_run),
                                        tint = colors.dangerRemoved,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.WARNING)
                                            onCancelTimer(timer.timerId)
                                        },
                                    )
                                }
                            }
                        }

                        item(key = "timer_details", contentType = "detail_card") {
                            val (tLabel, tColor) = timerStateBadge(timer.state)
                            Box(
                                modifier = Modifier.padding(
                                    top = if (timer.state == FfiConditionalTimerState.ARMED) OrbitSpacing.sm else 0.dp,
                                ),
                            ) {
                                OrbitGroupedInsetCard {
                                    Row(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 14.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                        horizontalArrangement = Arrangement.SpaceBetween,
                                    ) {
                                        OrbitSettingsBadgePill(label = tLabel, color = tColor)
                                        if (timer.state == FfiConditionalTimerState.ARMED) {
                                            TimerCountdownBadge(fireAtMs = timer.fireAtMs)
                                        }
                                    }
                                    OrbitSettingsCardDivider()
                                    OrbitSettingsKeyValueRow(
                                        label = stringResource(R.string.w2_auto_field_condition),
                                        value = timer.conditionLabel.ifBlank { stringResource(R.string.w2_auto_timer_cond_never) },
                                    )
                                    OrbitSettingsCardDivider()
                                    OrbitSettingsKeyValueRow(
                                        label = stringResource(R.string.w2_auto_field_duration),
                                        value = formatCountdownSeconds(timer.durationSeconds.toLong()),
                                    )
                                    timer.resolvedReason?.takeIf { it.isNotBlank() }?.let { reason ->
                                        OrbitSettingsCardDivider()
                                        OrbitSettingsKeyValueRow(
                                            label = automationDetailLabel(AutomationDetailField.RESULT),
                                            value = reason,
                                        )
                                    }
                                }
                            }
                        }

                        item(key = "timer_prompt", contentType = "prompt_card") {
                            Column(modifier = Modifier.padding(top = OrbitSpacing.md)) {
                                OrbitGroupedSectionHeader(title = stringResource(R.string.w2_auto_prompt_section))
                                OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.lg)) {
                                    Text(
                                        text = timer.prompt,
                                        style = typography.subhead,
                                        color = colors.fgPrimary,
                                    )
                                }
                            }
                        }
                    }

                    AutomationKind.MONITOR -> {
                        if (monitor == null) {
                            item(key = "monitor_missing") {
                                OrbitSettingsMessageCard(text = stringResource(R.string.w2_auto_empty_filter_title))
                            }
                            return@LazyColumn
                        }
                        if (isMonitorActive(monitor.status)) {
                            item(key = "monitor_actions", contentType = "action_strip") {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .horizontalScroll(rememberScrollState()),
                                ) {
                                    DetailActionPill(
                                        iconRes = OrbitLucideIcons.Square,
                                        label = stringResource(R.string.w2_auto_action_stop),
                                        tint = colors.dangerRemoved,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.WARNING)
                                            onStopMonitor(monitor.monitorId)
                                        },
                                    )
                                }
                            }
                        }

                        item(key = "monitor_details", contentType = "detail_card") {
                            val (mLabel, mColor) = monitorStatusBadge(monitor.status)
                            Box(
                                modifier = Modifier.padding(
                                    top = if (isMonitorActive(monitor.status)) OrbitSpacing.sm else 0.dp,
                                ),
                            ) {
                                OrbitGroupedInsetCard {
                                    OrbitSettingsKeyValueRow(
                                        label = stringResource(R.string.w2_auto_detail_monitor),
                                        value = mLabel,
                                        valueColor = mColor,
                                    )
                                    OrbitSettingsCardDivider()
                                    OrbitSettingsKeyValueRow(
                                        label = stringResource(R.string.w2_auto_field_monitor_kind),
                                        value = monitorKindSummary(monitor.kind),
                                    )
                                    OrbitSettingsCardDivider()
                                    OrbitSettingsKeyValueRow(
                                        label = automationDetailLabel(AutomationDetailField.MATCHES),
                                        value = monitor.matchCount.toString(),
                                    )
                                }
                            }
                        }

                        monitor.lastEventPreview?.takeIf { it.isNotBlank() }?.let { preview ->
                            item(key = "monitor_preview", contentType = "preview_card") {
                                Box(modifier = Modifier.padding(top = OrbitSpacing.md)) {
                                    OrbitGroupedInsetCard(contentPadding = PaddingValues(OrbitSpacing.lg)) {
                                        Text(
                                            text = preview,
                                            style = typography.code,
                                            color = colors.fgSecondary,
                                        )
                                    }
                                }
                            }
                        }
                    }

                    AutomationKind.WORKFLOW -> {
                        if (workflow == null) {
                            item(key = "wf_missing") {
                                OrbitSettingsMessageCard(text = stringResource(R.string.w2_auto_empty_filter_title))
                            }
                            return@LazyColumn
                        }
                        if (isWorkflowActive(workflow.status)) {
                            item(key = "wf_actions", contentType = "action_strip") {
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .horizontalScroll(rememberScrollState()),
                                ) {
                                    DetailActionPill(
                                        iconRes = OrbitLucideIcons.Square,
                                        label = stringResource(R.string.w2_auto_action_cancel_run),
                                        tint = colors.dangerRemoved,
                                        onClick = {
                                            haptics.perform(OrbitHapticTier.WARNING)
                                            onCancelWorkflow(workflow.runId)
                                        },
                                    )
                                }
                            }
                        }

                        item(key = "wf_details", contentType = "detail_card") {
                            val (wLabel, wColor) = workflowStatusBadge(workflow.status)
                            Box(
                                modifier = Modifier.padding(
                                    top = if (isWorkflowActive(workflow.status)) OrbitSpacing.sm else 0.dp,
                                ),
                            ) {
                                OrbitGroupedInsetCard {
                                    OrbitSettingsKeyValueRow(
                                        label = stringResource(R.string.w2_auto_detail_workflow),
                                        value = wLabel,
                                        valueColor = wColor,
                                    )
                                    OrbitSettingsCardDivider()
                                    OrbitSettingsKeyValueRow(
                                        label = automationDetailLabel(AutomationDetailField.KIND),
                                        value = workflowKindLabel(workflow.kind),
                                    )
                                    OrbitSettingsCardDivider()
                                    OrbitSettingsKeyValueRow(
                                        label = automationDetailLabel(AutomationDetailField.WORKSPACE),
                                        value = OrbitFormatters.shortPath(workflow.workspaceCwd),
                                    )
                                }
                            }
                        }

                        if (workflow.steps.isNotEmpty()) {
                            item(key = "wf_steps_header", contentType = "section_header") {
                                OrbitGroupedSectionHeader(
                                    title = stringResource(R.string.w2_auto_steps_section),
                                    modifier = Modifier.padding(top = OrbitSpacing.md),
                                )
                            }
                            itemsIndexed(
                                items = workflow.steps,
                                key = { idx, step -> "step:$idx:${step.name}" },
                                contentType = { _, _ -> "workflow_step" },
                            ) { idx, step ->
                                val (stLabel, stColor) = workflowStepStatusBadge(step.status)
                                OrbitSegmentedCardSlot(
                                    isFirst = idx == 0,
                                    isLast = idx == workflow.steps.lastIndex,
                                    dividerStartPadding = OrbitSpacing.lg,
                                    dividerEndPadding = OrbitSpacing.lg,
                                ) {
                                    Column(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .semantics(mergeDescendants = true) {}
                                            .padding(horizontal = OrbitSpacing.lg, vertical = 12.dp),
                                        verticalArrangement = Arrangement.spacedBy(4.dp),
                                    ) {
                                        Row(
                                            modifier = Modifier.fillMaxWidth(),
                                            verticalAlignment = Alignment.CenterVertically,
                                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                                        ) {
                                            Text(
                                                text = step.name,
                                                style = typography.subheadMedium,
                                                color = colors.fgPrimary,
                                                maxLines = 1,
                                                overflow = TextOverflow.Ellipsis,
                                                modifier = Modifier.weight(1f),
                                            )
                                            if (step.isWinner) {
                                                OrbitSettingsBadgePill(
                                                    label = automationDetailLabel(AutomationDetailField.WINNER),
                                                    color = colors.directAdded,
                                                )
                                            }
                                            OrbitSettingsBadgePill(label = stLabel, color = stColor)
                                        }
                                        if (step.diffFiles > 0u) {
                                            val filesLabel = if (step.diffFiles == 1u) {
                                                stringResource(R.string.wave1_shell_files_count_one)
                                            } else {
                                                stringResource(
                                                    R.string.wave1_shell_files_count_many,
                                                    step.diffFiles.toInt(),
                                                )
                                            }
                                            Text(
                                                text = "+${step.diffAdditions} -${step.diffDeletions} · $filesLabel",
                                                style = typography.code,
                                                color = colors.fgMuted,
                                            )
                                        }
                                        step.error?.takeIf { it.isNotBlank() }?.let { err ->
                                            Text(
                                                text = err,
                                                style = typography.meta,
                                                color = colors.dangerRemoved,
                                                maxLines = 3,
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
        }
    }
}

@Composable
private fun ScheduleRunRow(run: FfiScheduleRunRecord) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val (iconRes, tint) = when (run.status) {
        FfiScheduleRunStatus.SUCCEEDED -> OrbitLucideIcons.CircleCheck to colors.directAdded
        FfiScheduleRunStatus.FAILED -> OrbitLucideIcons.CircleX to colors.dangerRemoved
        FfiScheduleRunStatus.RUNNING -> OrbitLucideIcons.Clock to colors.info
        FfiScheduleRunStatus.SKIPPED -> OrbitLucideIcons.Circle to colors.fgMuted
    }
    val fallbackStatusLabel = when (run.status) {
        FfiScheduleRunStatus.SUCCEEDED -> stringResource(R.string.w2_auto_status_succeeded)
        FfiScheduleRunStatus.FAILED -> stringResource(R.string.w2_auto_status_failed)
        FfiScheduleRunStatus.RUNNING -> stringResource(R.string.w2_auto_status_running)
        FfiScheduleRunStatus.SKIPPED -> "Skipped"
    }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) {}
            .padding(horizontal = OrbitSpacing.lg, vertical = 11.dp),
        verticalAlignment = Alignment.Top,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        OrbitLucideIcon(
            iconRes = iconRes,
            contentDescription = null,
            tint = tint,
            size = 16.dp,
            modifier = Modifier.padding(top = 2.dp),
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = shortRfcTimestamp(run.startedAtRfc3339),
                style = typography.code,
                color = colors.fgMuted,
            )
            val detailText = run.error?.takeIf { it.isNotBlank() }
                ?: run.summary?.takeIf { it.isNotBlank() }
                ?: fallbackStatusLabel
            Text(
                text = detailText,
                style = typography.meta,
                color = if (!run.error.isNullOrBlank()) colors.dangerRemoved else colors.fgSecondary,
                maxLines = 3,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

@Composable
private fun DetailActionPill(
    @DrawableRes iconRes: Int,
    label: String,
    tint: Color,
    onClick: () -> Unit,
) {
    AutomationPillHitBox(
        onClick = onClick,
        backgroundColor = tint.copy(alpha = 0.13f),
        visualMinHeight = 36.dp,
        horizontalPadding = 14.dp,
        verticalPadding = 7.dp,
        contentSpacing = 6.dp,
    ) {
        OrbitLucideIcon(
            iconRes = iconRes,
            contentDescription = null,
            tint = tint,
            size = 14.dp,
        )
        Text(
            text = label,
            style = OrbitTheme.typography.metaSemiBold,
            color = tint,
            maxLines = 1,
        )
    }
}

// ---------------------------------------------------------------------------
// In-Page Edit Schedule Form (uses OrbitAndroidStore.updateSchedule Parity RPC)
// ---------------------------------------------------------------------------

@Composable
private fun AutomationEditSchedulePage(
    store: OrbitAndroidStore,
    hostId: String?,
    schedule: FfiScheduleSpec?,
    onSaved: () -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = rememberOrbitHaptics()
    val coroutineScope = rememberCoroutineScope()

    var name by remember(schedule?.scheduleId) { mutableStateOf(schedule?.name.orEmpty()) }
    var cronExpr by remember(schedule?.scheduleId) { mutableStateOf(schedule?.cronExpr.orEmpty()) }
    var prompt by remember(schedule?.scheduleId) { mutableStateOf(schedule?.prompt.orEmpty()) }
    var archiveOnFinish by remember(schedule?.scheduleId) { mutableStateOf(schedule?.archiveOnFinish ?: true) }
    var saving by remember { mutableStateOf(false) }

    val canSave = schedule != null &&
        name.isNotBlank() &&
        cronExpr.isNotBlank() &&
        prompt.isNotBlank() &&
        !saving

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_auto_edit_schedule_title),
            onBack = onBack,
        )

        LazyColumn(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .imePadding()
                .navigationBarsPadding(),
            contentPadding = PaddingValues(
                start = OrbitSpacing.lg,
                end = OrbitSpacing.lg,
                top = OrbitSpacing.sm,
                bottom = OrbitSpacing.xxl,
            ),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
        ) {
            if (schedule == null) {
                item(key = "edit_missing") {
                    OrbitSettingsMessageCard(text = stringResource(R.string.w2_auto_empty_filter_title))
                }
                return@LazyColumn
            }

            item(key = "edit_form_card") {
                OrbitGroupedInsetCard {
                    OrbitSettingsTextFieldRow(
                        label = stringResource(R.string.w2_auto_field_name),
                        placeholder = stringResource(R.string.w2_auto_field_name_ph),
                        value = name,
                        onValueChange = { name = it },
                    )
                    OrbitSettingsCardDivider()
                    CronPresetEditorRow(
                        cronExpr = cronExpr,
                        onCronChange = { cronExpr = it },
                    )
                    OrbitSettingsCardDivider()
                    OrbitSettingsToggleRow(
                        title = stringResource(R.string.w2_auto_field_archive),
                        checked = archiveOnFinish,
                        onCheckedChange = { archiveOnFinish = it },
                    )
                    OrbitSettingsCardDivider()
                    AutomationMultilineFieldRow(
                        label = stringResource(R.string.w2_auto_field_prompt),
                        placeholder = stringResource(R.string.w2_auto_field_prompt_ph),
                        value = prompt,
                        onValueChange = { prompt = it },
                    )
                }
            }

            item(key = "edit_save_btn") {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(RoundedCornerShape(12.dp))
                        .background(if (canSave) colors.primary else colors.subtleFill)
                        .clickable(enabled = canSave, role = Role.Button) {
                            haptics.perform(OrbitHapticTier.ACTION)
                            saving = true
                            coroutineScope.launch {
                                var savedOk = false
                                try {
                                    when (
                                        val outcome = store.updateSchedule(
                                            hostId = hostId,
                                            scheduleId = schedule.scheduleId,
                                            name = name.trim(),
                                            cronExpr = cronExpr.trim(),
                                            prompt = prompt.trim(),
                                            archiveOnFinish = archiveOnFinish,
                                        )
                                    ) {
                                        is OrbitScopedOutcome.Success -> {
                                            store.showToast(context.getString(R.string.w2_auto_schedule_updated_toast))
                                            savedOk = true
                                        }

                                        is OrbitScopedOutcome.Failure -> {
                                            store.showToast(outcome.message)
                                        }

                                        OrbitScopedOutcome.Stale -> Unit
                                    }
                                } finally {
                                    saving = false
                                }
                                if (savedOk) {
                                    onSaved()
                                }
                            }
                        }
                        .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    if (saving) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(18.dp),
                            strokeWidth = 2.dp,
                            color = if (canSave) colors.onPrimary else colors.fgMuted,
                        )
                    } else {
                        Text(
                            text = stringResource(R.string.w2_settings_action_save),
                            style = typography.subheadSemiBold,
                            color = if (canSave) colors.onPrimary else colors.fgMuted,
                        )
                    }
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// In-Page Create Flow for All 5 Automation Types
// ---------------------------------------------------------------------------

private enum class MonitorFormKind(@StringRes val labelRes: Int) {
    COMMAND(R.string.w2_auto_monitor_kind_cmd),
    LOG_FILE(R.string.w2_auto_monitor_kind_log),
    HTTP(R.string.w2_auto_monitor_kind_http),
}

private enum class TimerFormCondition(@StringRes val labelRes: Int) {
    NEVER(R.string.w2_auto_timer_cond_never),
    ANY_MESSAGE(R.string.w2_auto_timer_cond_any),
    SUBAGENTS(R.string.w2_auto_timer_cond_subagents),
    PEERS(R.string.w2_auto_timer_cond_peers),
}

@Composable
private fun AutomationCreatePage(
    ui: OrbitUiState,
    store: OrbitAndroidStore,
    targetHostId: String,
    initialKind: AutomationKind,
    prefillName: String,
    prefillCron: String,
    prefillPrompt: String,
    activeCwd: String,
    defaultProvider: FfiProviderKind,
    onCreateSchedule: (
        name: String,
        cronExpr: String,
        prompt: String,
        worktree: Boolean,
        archiveOnFinish: Boolean,
    ) -> Unit,
    onCreatedOther: () -> Unit,
    onBack: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val context = LocalContext.current
    val haptics = rememberOrbitHaptics()

    var kind by remember(initialKind) { mutableStateOf(initialKind) }

    // Schedule fields
    var schedName by remember(prefillName) { mutableStateOf(prefillName) }
    var schedCron by remember(prefillCron) { mutableStateOf(prefillCron.ifBlank { "0 9 * * *" }) }
    var schedPrompt by remember(prefillPrompt) { mutableStateOf(prefillPrompt) }
    var schedWorktree by remember { mutableStateOf(false) }
    var schedArchive by remember { mutableStateOf(true) }

    // Goal fields
    var goalObjective by remember { mutableStateOf("") }
    var goalCriteriaText by remember { mutableStateOf("") }
    var goalVerifyCmd by remember { mutableStateOf("") }
    var goalMaxIter by remember { mutableStateOf("8") }

    // Timer fields
    var timerSeconds by remember { mutableStateOf("300") }
    var timerCondition by remember { mutableStateOf(TimerFormCondition.NEVER) }
    var timerPrompt by remember { mutableStateOf("") }

    // Monitor fields
    var monName by remember { mutableStateOf("") }
    var monKind by remember { mutableStateOf(MonitorFormKind.LOG_FILE) }
    var monTarget by remember { mutableStateOf("") }
    var monPattern by remember { mutableStateOf("") }

    // Workflow fields
    var wfName by remember { mutableStateOf("") }
    var wfPrompt by remember { mutableStateOf("") }

    val canSubmit = targetHostId.isNotBlank() && when (kind) {
        AutomationKind.SCHEDULE -> schedName.isNotBlank() && schedCron.isNotBlank() && schedPrompt.isNotBlank()
        AutomationKind.GOAL -> goalObjective.isNotBlank()
        AutomationKind.TIMER -> (timerSeconds.trim().toULongOrNull() ?: 0uL) > 0uL && timerPrompt.isNotBlank()
        AutomationKind.MONITOR -> monName.isNotBlank() && monTarget.isNotBlank()
        AutomationKind.WORKFLOW -> wfName.isNotBlank() && wfPrompt.isNotBlank()
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.groupedCanvas),
    ) {
        OrbitSettingsTopBar(
            title = stringResource(R.string.w2_auto_new_title),
            onBack = onBack,
        )

        LazyColumn(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .imePadding()
                .navigationBarsPadding(),
            contentPadding = PaddingValues(
                start = OrbitSpacing.lg,
                end = OrbitSpacing.lg,
                top = OrbitSpacing.sm,
                bottom = OrbitSpacing.xxl,
            ),
            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
        ) {
            // Kind selector pills
            item(key = "create_kind_selector") {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                ) {
                    AutomationKind.entries.forEach { entry ->
                        val selected = entry == kind
                        AutomationPillHitBox(
                            onClick = {
                                if (kind != entry) {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    kind = entry
                                }
                            },
                            selected = selected,
                            backgroundColor = if (selected) colors.primary else colors.elevated,
                            borderColor = if (selected) null else colors.hairline,
                        ) {
                            OrbitLucideIcon(
                                iconRes = entry.iconRes,
                                contentDescription = null,
                                tint = if (selected) colors.onPrimary else colors.fgSecondary,
                                size = 14.dp,
                            )
                            Text(
                                text = stringResource(entry.labelRes),
                                style = typography.metaSemiBold,
                                color = if (selected) colors.onPrimary else colors.fgSecondary,
                                maxLines = 1,
                            )
                        }
                    }
                }
            }

            when (kind) {
                AutomationKind.SCHEDULE -> {
                    item(key = "create_schedule_templates") {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .horizontalScroll(rememberScrollState()),
                            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                        ) {
                            AUTOMATION_TEMPLATES.forEach { tpl ->
                                val tTitle = stringResource(tpl.titleRes)
                                val tPrompt = context.getString(tpl.promptRes)
                                AutomationPillHitBox(
                                    onClick = {
                                        haptics.perform(OrbitHapticTier.SELECTION)
                                        schedName = tTitle
                                        schedCron = tpl.cronExpr
                                        schedPrompt = tPrompt
                                    },
                                    backgroundColor = colors.elevated,
                                    borderColor = colors.hairline,
                                    visualMinHeight = 32.dp,
                                    horizontalPadding = 11.dp,
                                ) {
                                    Text(
                                        text = tTitle,
                                        style = typography.metaMedium,
                                        color = colors.fgSecondary,
                                        maxLines = 1,
                                    )
                                }
                            }
                        }
                    }

                    item(key = "create_schedule_form") {
                        OrbitGroupedInsetCard {
                            OrbitSettingsTextFieldRow(
                                label = stringResource(R.string.w2_auto_field_name),
                                placeholder = stringResource(R.string.w2_auto_field_name_ph),
                                value = schedName,
                                onValueChange = { schedName = it },
                            )
                            OrbitSettingsCardDivider()
                            CronPresetEditorRow(
                                cronExpr = schedCron,
                                onCronChange = { schedCron = it },
                            )
                            OrbitSettingsCardDivider()
                            OrbitSettingsToggleRow(
                                title = stringResource(R.string.w2_auto_field_worktree),
                                checked = schedWorktree,
                                onCheckedChange = { schedWorktree = it },
                            )
                            OrbitSettingsCardDivider()
                            OrbitSettingsToggleRow(
                                title = stringResource(R.string.w2_auto_field_archive),
                                checked = schedArchive,
                                onCheckedChange = { schedArchive = it },
                            )
                            OrbitSettingsCardDivider()
                            val promptFieldTitle = stringResource(R.string.w2_auto_field_prompt)
                            val promptLabel = remember(promptFieldTitle, defaultProvider, activeCwd) {
                                listOf(
                                    promptFieldTitle,
                                    OrbitFormatters.providerShortLabel(defaultProvider),
                                    OrbitFormatters.shortPath(activeCwd),
                                ).filter { it.isNotBlank() }.joinToString(" · ")
                            }
                            AutomationMultilineFieldRow(
                                label = promptLabel,
                                placeholder = stringResource(R.string.w2_auto_field_prompt_ph),
                                value = schedPrompt,
                                onValueChange = { schedPrompt = it },
                            )
                        }
                    }
                }

                AutomationKind.GOAL -> {
                    item(key = "create_goal_form") {
                        OrbitGroupedInsetCard {
                            AutomationMultilineFieldRow(
                                label = stringResource(R.string.w2_auto_field_objective),
                                placeholder = stringResource(R.string.w2_auto_field_objective_ph),
                                value = goalObjective,
                                onValueChange = { goalObjective = it },
                            )
                            OrbitSettingsCardDivider()
                            AutomationMultilineFieldRow(
                                label = stringResource(R.string.w2_auto_field_criteria),
                                placeholder = "All tests pass\nZero lint warnings",
                                value = goalCriteriaText,
                                onValueChange = { goalCriteriaText = it },
                                minHeightDp = 64,
                            )
                            OrbitSettingsCardDivider()
                            OrbitSettingsTextFieldRow(
                                label = stringResource(R.string.w2_auto_field_verify_cmd),
                                placeholder = stringResource(R.string.w2_auto_field_verify_cmd_ph),
                                value = goalVerifyCmd,
                                isMono = true,
                                onValueChange = { goalVerifyCmd = it },
                            )
                            OrbitSettingsCardDivider()
                            NumericFieldRow(
                                label = stringResource(R.string.w2_auto_field_max_iter),
                                value = goalMaxIter,
                                onValueChange = { goalMaxIter = it.filter(Char::isDigit) },
                            )
                        }
                    }
                }

                AutomationKind.TIMER -> {
                    item(key = "create_timer_form") {
                        OrbitGroupedInsetCard {
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                Text(
                                    text = stringResource(R.string.w2_auto_field_duration),
                                    style = typography.metaMedium,
                                    color = colors.fgSecondary,
                                )
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .horizontalScroll(rememberScrollState()),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                ) {
                                    listOf(
                                        60 to R.string.w2_auto_timer_1m,
                                        300 to R.string.w2_auto_timer_5m,
                                        900 to R.string.w2_auto_timer_15m,
                                        1800 to R.string.w2_auto_timer_30m,
                                    ).forEach { (secs, resId) ->
                                        val active = timerSeconds.trim() == secs.toString()
                                        AutomationPillHitBox(
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                timerSeconds = secs.toString()
                                            },
                                            selected = active,
                                            backgroundColor = if (active) colors.primary else colors.subtleFill,
                                            visualMinHeight = 32.dp,
                                        ) {
                                            Text(
                                                text = stringResource(resId),
                                                style = typography.metaSemiBold,
                                                color = if (active) colors.onPrimary else colors.fgSecondary,
                                                maxLines = 1,
                                            )
                                        }
                                    }
                                }
                            }
                            OrbitSettingsCardDivider()
                            NumericFieldRow(
                                label = stringResource(R.string.w2_auto_field_duration_secs),
                                value = timerSeconds,
                                onValueChange = { timerSeconds = it.filter(Char::isDigit) },
                            )
                            OrbitSettingsCardDivider()
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                Text(
                                    text = stringResource(R.string.w2_auto_field_condition),
                                    style = typography.metaMedium,
                                    color = colors.fgSecondary,
                                )
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .horizontalScroll(rememberScrollState()),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                ) {
                                    TimerFormCondition.entries.forEach { cond ->
                                        val active = cond == timerCondition
                                        AutomationPillHitBox(
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                timerCondition = cond
                                            },
                                            selected = active,
                                            backgroundColor = if (active) colors.primary else colors.subtleFill,
                                            visualMinHeight = 32.dp,
                                            horizontalPadding = 11.dp,
                                        ) {
                                            Text(
                                                text = stringResource(cond.labelRes),
                                                style = typography.metaSemiBold,
                                                color = if (active) colors.onPrimary else colors.fgSecondary,
                                                maxLines = 1,
                                            )
                                        }
                                    }
                                }
                            }
                            OrbitSettingsCardDivider()
                            AutomationMultilineFieldRow(
                                label = stringResource(R.string.w2_auto_field_prompt),
                                placeholder = stringResource(R.string.w2_auto_field_prompt_ph),
                                value = timerPrompt,
                                onValueChange = { timerPrompt = it },
                            )
                        }
                    }
                }

                AutomationKind.MONITOR -> {
                    item(key = "create_monitor_form") {
                        OrbitGroupedInsetCard {
                            OrbitSettingsTextFieldRow(
                                label = stringResource(R.string.w2_auto_field_name),
                                placeholder = "Build Log Watcher",
                                value = monName,
                                onValueChange = { monName = it },
                            )
                            OrbitSettingsCardDivider()
                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
                                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                            ) {
                                Text(
                                    text = stringResource(R.string.w2_auto_field_monitor_kind),
                                    style = typography.metaMedium,
                                    color = colors.fgSecondary,
                                )
                                Row(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .horizontalScroll(rememberScrollState()),
                                    horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
                                ) {
                                    MonitorFormKind.entries.forEach { mk ->
                                        val active = mk == monKind
                                        AutomationPillHitBox(
                                            onClick = {
                                                haptics.perform(OrbitHapticTier.SELECTION)
                                                monKind = mk
                                            },
                                            selected = active,
                                            backgroundColor = if (active) colors.primary else colors.subtleFill,
                                            visualMinHeight = 32.dp,
                                            horizontalPadding = 11.dp,
                                        ) {
                                            Text(
                                                text = stringResource(mk.labelRes),
                                                style = typography.metaSemiBold,
                                                color = if (active) colors.onPrimary else colors.fgSecondary,
                                                maxLines = 1,
                                            )
                                        }
                                    }
                                }
                            }
                            OrbitSettingsCardDivider()
                            val targetLabelRes = when (monKind) {
                                MonitorFormKind.COMMAND -> R.string.w2_auto_field_target_cmd
                                MonitorFormKind.LOG_FILE -> R.string.w2_auto_field_target_log
                                MonitorFormKind.HTTP -> R.string.w2_auto_field_target_http
                            }
                            val targetPh = when (monKind) {
                                MonitorFormKind.COMMAND -> "tail -f /var/log/app.log"
                                MonitorFormKind.LOG_FILE -> "/var/log/app.log"
                                MonitorFormKind.HTTP -> "https://api.example.com/health"
                            }
                            OrbitSettingsTextFieldRow(
                                label = stringResource(targetLabelRes),
                                placeholder = targetPh,
                                value = monTarget,
                                isMono = true,
                                onValueChange = { monTarget = it },
                            )
                            if (monKind != MonitorFormKind.HTTP) {
                                OrbitSettingsCardDivider()
                                OrbitSettingsTextFieldRow(
                                    label = stringResource(R.string.w2_auto_field_pattern),
                                    placeholder = "ERROR|WARN",
                                    value = monPattern,
                                    isMono = true,
                                    onValueChange = { monPattern = it },
                                )
                            }
                        }
                    }
                }

                AutomationKind.WORKFLOW -> {
                    item(key = "create_workflow_form") {
                        OrbitGroupedInsetCard {
                            OrbitSettingsTextFieldRow(
                                label = stringResource(R.string.w2_auto_field_name),
                                placeholder = "Release Verification DAG",
                                value = wfName,
                                onValueChange = { wfName = it },
                            )
                            OrbitSettingsCardDivider()
                            AutomationMultilineFieldRow(
                                label = stringResource(R.string.w2_auto_field_prompt),
                                placeholder = stringResource(R.string.w2_auto_field_prompt_ph),
                                value = wfPrompt,
                                onValueChange = { wfPrompt = it },
                            )
                        }
                    }
                }
            }

            item(key = "create_submit_btn") {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = OrbitSpacing.touchTarget)
                        .clip(RoundedCornerShape(12.dp))
                        .background(if (canSubmit) colors.primary else colors.subtleFill)
                        .clickable(enabled = canSubmit, role = Role.Button) {
                            haptics.perform(OrbitHapticTier.ACTION)
                            when (kind) {
                                AutomationKind.SCHEDULE -> {
                                    onCreateSchedule(
                                        schedName.trim(),
                                        schedCron.trim(),
                                        schedPrompt.trim(),
                                        schedWorktree,
                                        schedArchive,
                                    )
                                }

                                AutomationKind.GOAL -> {
                                    val criteria = goalCriteriaText
                                        .lines()
                                        .map { it.trim() }
                                        .filter { it.isNotEmpty() }
                                    val verify = goalVerifyCmd.trim().takeIf { it.isNotEmpty() }
                                    val maxIt = goalMaxIter.trim().toUIntOrNull()?.takeIf { it > 0u }
                                    store.startGoalRun(
                                        objective = goalObjective.trim(),
                                        criteria = criteria,
                                        verifyCommand = verify,
                                        maxIterations = maxIt,
                                        hostId = targetHostId,
                                    )
                                    onCreatedOther()
                                }

                                AutomationKind.TIMER -> {
                                    val secs = timerSeconds.trim().toULongOrNull() ?: 300uL
                                    val cond = when (timerCondition) {
                                        TimerFormCondition.NEVER -> TimerCondition.Never
                                        TimerFormCondition.ANY_MESSAGE -> TimerCondition.AnyMessage
                                        TimerFormCondition.SUBAGENTS -> TimerCondition.AllSubagentsSettled
                                        TimerFormCondition.PEERS -> TimerCondition.AllPeersSettled
                                    }
                                    store.createConditionalTimer(
                                        durationSecs = secs,
                                        prompt = timerPrompt.trim(),
                                        condition = cond,
                                        hostId = targetHostId,
                                    )
                                    onCreatedOther()
                                }

                                AutomationKind.MONITOR -> {
                                    val trimmedTarget = monTarget.trim()
                                    val trimmedPattern = monPattern.trim()
                                    val ffiKind = when (monKind) {
                                        MonitorFormKind.COMMAND -> {
                                            val parts = trimmedTarget.split(WHITESPACE_SPLIT_REGEX).filter { it.isNotEmpty() }
                                            MonitorKind.CommandStream(
                                                command = parts.firstOrNull().orEmpty(),
                                                args = parts.drop(1),
                                                pattern = trimmedPattern.takeIf { it.isNotEmpty() },
                                            )
                                        }

                                        MonitorFormKind.LOG_FILE -> {
                                            MonitorKind.LogFileTail(
                                                path = trimmedTarget,
                                                pattern = trimmedPattern.ifEmpty { ".*" },
                                            )
                                        }

                                        MonitorFormKind.HTTP -> {
                                            MonitorKind.HttpHealth(
                                                url = trimmedTarget,
                                                expectStatus = 200u,
                                                intervalSecs = 60uL,
                                            )
                                        }
                                    }
                                    store.createMonitorWatch(
                                        name = monName.trim(),
                                        kind = ffiKind,
                                        hostId = targetHostId,
                                    )
                                    onCreatedOther()
                                }

                                AutomationKind.WORKFLOW -> {
                                    store.startSimpleDagWorkflow(
                                        name = wfName.trim(),
                                        prompt = wfPrompt.trim(),
                                        hostId = targetHostId,
                                        cwd = activeCwd,
                                    )
                                    onCreatedOther()
                                }
                            }
                        }
                        .padding(horizontal = OrbitSpacing.md, vertical = 10.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = stringResource(R.string.w2_auto_create_cta),
                        style = typography.subheadSemiBold,
                        color = if (canSubmit) colors.onPrimary else colors.fgMuted,
                    )
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Form Helpers
// ---------------------------------------------------------------------------

@Composable
private fun CronPresetEditorRow(
    cronExpr: String,
    onCronChange: (String) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val presets = listOf(
        "0 9 * * *" to stringResource(R.string.w2_auto_cron_daily_time, "09:00"),
        "0 9 * * 1-5" to stringResource(R.string.w2_auto_cron_weekdays_time, "09:00"),
        "0 * * * *" to stringResource(R.string.w2_auto_cron_hourly),
        "*/15 * * * *" to stringResource(R.string.w2_auto_cron_every_15m),
    )

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
    ) {
        Text(
            text = stringResource(R.string.w2_auto_field_cadence),
            style = typography.metaMedium,
            color = colors.fgSecondary,
        )
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.xs),
        ) {
            presets.forEach { (expr, label) ->
                val active = cronExpr.trim() == expr
                AutomationPillHitBox(
                    onClick = {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onCronChange(expr)
                    },
                    selected = active,
                    backgroundColor = if (active) colors.primary else colors.subtleFill,
                    visualMinHeight = 32.dp,
                    horizontalPadding = 11.dp,
                ) {
                    Text(
                        text = label,
                        style = typography.metaSemiBold,
                        color = if (active) colors.onPrimary else colors.fgSecondary,
                        maxLines = 1,
                    )
                }
            }
        }
        val cronFocusRequester = remember { FocusRequester() }
        val cronInteraction = remember { MutableInteractionSource() }
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = OrbitSpacing.touchTarget)
                .clickable(
                    interactionSource = cronInteraction,
                    indication = null,
                ) {
                    cronFocusRequester.requestFocus()
                }
                .padding(vertical = 8.dp),
            contentAlignment = Alignment.CenterStart,
        ) {
            if (cronExpr.isEmpty()) {
                Text(
                    text = stringResource(R.string.w2_auto_field_cron_ph),
                    style = typography.code,
                    color = colors.fgMuted,
                )
            }
            BasicTextField(
                value = cronExpr,
                onValueChange = onCronChange,
                singleLine = true,
                textStyle = typography.code.copy(color = colors.fgPrimary),
                cursorBrush = SolidColor(colors.primary),
                modifier = Modifier
                    .fillMaxWidth()
                    .focusRequester(cronFocusRequester),
            )
        }
    }
}

@Composable
private fun NumericFieldRow(
    label: String,
    value: String,
    onValueChange: (String) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val focusRequester = remember { FocusRequester() }
    val interactionSource = remember { MutableInteractionSource() }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(
                interactionSource = interactionSource,
                indication = null,
            ) {
                focusRequester.requestFocus()
            }
            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Text(
            text = label,
            style = typography.metaMedium,
            color = colors.fgSecondary,
        )
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = OrbitSpacing.touchTarget),
            contentAlignment = Alignment.CenterStart,
        ) {
            BasicTextField(
                value = value,
                onValueChange = onValueChange,
                singleLine = true,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                textStyle = typography.code.copy(color = colors.fgPrimary),
                cursorBrush = SolidColor(colors.primary),
                modifier = Modifier
                    .fillMaxWidth()
                    .focusRequester(focusRequester),
            )
        }
    }
}

@Composable
private fun AutomationMultilineFieldRow(
    label: String,
    placeholder: String,
    value: String,
    onValueChange: (String) -> Unit,
    minHeightDp: Int = 88,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val focusRequester = remember { FocusRequester() }
    val interactionSource = remember { MutableInteractionSource() }
    val innerMinHeight = (minHeightDp - 16).coerceAtLeast(48).dp
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitSpacing.lg, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Text(
            text = label,
            style = typography.metaMedium,
            color = colors.fgSecondary,
            maxLines = 1,
            overflow = TextOverflow.MiddleEllipsis,
        )
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = minHeightDp.dp)
                .clip(RoundedCornerShape(10.dp))
                .background(colors.subtleFill, RoundedCornerShape(10.dp))
                .clickable(
                    interactionSource = interactionSource,
                    indication = null,
                ) {
                    focusRequester.requestFocus()
                }
                .padding(horizontal = 10.dp, vertical = 8.dp),
        ) {
            if (value.isEmpty()) {
                Text(
                    text = placeholder,
                    style = typography.subhead,
                    color = colors.fgMuted,
                )
            }
            BasicTextField(
                value = value,
                onValueChange = onValueChange,
                textStyle = typography.subhead.copy(color = colors.fgPrimary),
                cursorBrush = SolidColor(colors.primary),
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = innerMinHeight)
                    .focusRequester(focusRequester),
            )
        }
    }
}

// ---------------------------------------------------------------------------
// Status & Formatting Helpers
// ---------------------------------------------------------------------------

private fun isGoalActive(status: FfiGoalStatus): Boolean =
    status == FfiGoalStatus.RUNNING || status == FfiGoalStatus.VERIFYING || status == FfiGoalStatus.PAUSED

private fun isMonitorActive(status: FfiMonitorStatus): Boolean =
    status == FfiMonitorStatus.ACTIVE || status == FfiMonitorStatus.PAUSED || status == FfiMonitorStatus.TRIGGERED

private fun isWorkflowActive(status: FfiWorkflowRunStatus): Boolean =
    status == FfiWorkflowRunStatus.PENDING || status == FfiWorkflowRunStatus.RUNNING

@Composable
private fun scheduleStatusBadge(status: FfiScheduleStatus): Pair<String, Color> {
    val colors = OrbitTheme.colors
    return when (status) {
        FfiScheduleStatus.ACTIVE -> stringResource(R.string.w2_auto_status_active) to colors.directAdded
        FfiScheduleStatus.PAUSED -> stringResource(R.string.w2_auto_status_paused) to colors.warning
        FfiScheduleStatus.COMPLETED -> stringResource(R.string.w2_auto_status_completed) to colors.fgMuted
    }
}

@Composable
private fun goalStatusBadge(status: FfiGoalStatus): Pair<String, Color> {
    val colors = OrbitTheme.colors
    return when (status) {
        FfiGoalStatus.RUNNING -> stringResource(R.string.w2_auto_status_running) to colors.info
        FfiGoalStatus.VERIFYING -> stringResource(R.string.w2_auto_status_verifying) to colors.relay
        FfiGoalStatus.PAUSED -> stringResource(R.string.w2_auto_status_paused) to colors.warning
        FfiGoalStatus.SUCCEEDED -> stringResource(R.string.w2_auto_status_succeeded) to colors.directAdded
        FfiGoalStatus.FAILED -> stringResource(R.string.w2_auto_status_failed) to colors.dangerRemoved
        FfiGoalStatus.CANCELED -> stringResource(R.string.w2_auto_status_canceled) to colors.fgMuted
    }
}

@Composable
private fun timerStateBadge(state: FfiConditionalTimerState): Pair<String, Color> {
    val colors = OrbitTheme.colors
    return when (state) {
        FfiConditionalTimerState.ARMED -> stringResource(R.string.w2_auto_status_armed) to colors.info
        FfiConditionalTimerState.FIRED -> stringResource(R.string.w2_auto_status_triggered) to colors.directAdded
        FfiConditionalTimerState.CANCELED_EARLY,
        FfiConditionalTimerState.CANCELED_MANUAL,
        -> stringResource(R.string.w2_auto_status_canceled) to colors.fgMuted
    }
}

@Composable
private fun monitorStatusBadge(status: FfiMonitorStatus): Pair<String, Color> {
    val colors = OrbitTheme.colors
    return when (status) {
        FfiMonitorStatus.ACTIVE -> stringResource(R.string.w2_auto_status_active) to colors.directAdded
        FfiMonitorStatus.PAUSED -> stringResource(R.string.w2_auto_status_paused) to colors.warning
        FfiMonitorStatus.TRIGGERED -> stringResource(R.string.w2_auto_status_triggered) to colors.info
        FfiMonitorStatus.STOPPED -> stringResource(R.string.w2_auto_status_stopped) to colors.fgMuted
        FfiMonitorStatus.ERROR -> stringResource(R.string.w2_auto_status_failed) to colors.dangerRemoved
    }
}

@Composable
private fun workflowStatusBadge(status: FfiWorkflowRunStatus): Pair<String, Color> {
    val colors = OrbitTheme.colors
    return when (status) {
        FfiWorkflowRunStatus.PENDING -> stringResource(R.string.w2_auto_status_pending) to colors.fgSecondary
        FfiWorkflowRunStatus.RUNNING -> stringResource(R.string.w2_auto_status_running) to colors.info
        FfiWorkflowRunStatus.SUCCEEDED -> stringResource(R.string.w2_auto_status_succeeded) to colors.directAdded
        FfiWorkflowRunStatus.PARTIAL_FAILURE -> stringResource(R.string.w2_auto_status_failed) to colors.warning
        FfiWorkflowRunStatus.FAILED -> stringResource(R.string.w2_auto_status_failed) to colors.dangerRemoved
        FfiWorkflowRunStatus.CANCELED -> stringResource(R.string.w2_auto_status_canceled) to colors.fgMuted
    }
}

@Composable
private fun workflowStepStatusBadge(status: FfiWorkflowStepStatus): Pair<String, Color> {
    val colors = OrbitTheme.colors
    return when (status) {
        FfiWorkflowStepStatus.PENDING -> stringResource(R.string.w2_auto_status_pending) to colors.fgMuted
        FfiWorkflowStepStatus.RUNNING -> stringResource(R.string.w2_auto_status_running) to colors.info
        FfiWorkflowStepStatus.VERIFYING -> stringResource(R.string.w2_auto_status_verifying) to colors.relay
        FfiWorkflowStepStatus.SUCCEEDED -> stringResource(R.string.w2_auto_status_succeeded) to colors.directAdded
        FfiWorkflowStepStatus.FAILED -> stringResource(R.string.w2_auto_status_failed) to colors.dangerRemoved
        FfiWorkflowStepStatus.CANCELED,
        FfiWorkflowStepStatus.SKIPPED,
        -> stringResource(R.string.w2_auto_status_canceled) to colors.fgMuted
    }
}

@DrawableRes
private fun monitorKindIcon(kind: FfiMonitorKind): Int = when (kind) {
    is FfiMonitorKind.CommandStream -> OrbitLucideIcons.Terminal
    is FfiMonitorKind.LogFileTail -> OrbitLucideIcons.FileText
    is FfiMonitorKind.HttpHealth -> OrbitLucideIcons.Globe
}

private fun monitorKindSummary(kind: FfiMonitorKind): String = when (kind) {
    is FfiMonitorKind.CommandStream -> {
        if (kind.args.isEmpty()) kind.command else "${kind.command} ${kind.args.joinToString(" ")}"
    }

    is FfiMonitorKind.LogFileTail -> OrbitFormatters.shortPath(kind.path)
    is FfiMonitorKind.HttpHealth -> kind.url
}

private enum class AutomationDetailField {
    WORKSPACE,
    PROVIDER,
    NEXT,
    RESULT,
    MATCHES,
    KIND,
    WINNER,
}

@Composable
private fun automationDetailLabel(field: AutomationDetailField): String {
    val locales = LocalConfiguration.current.locales
    val lang = (if (!locales.isEmpty) locales[0]?.language else Locale.getDefault().language)
        ?.lowercase(Locale.ROOT)
        .orEmpty()
    return when (lang) {
        "zh" -> when (field) {
            AutomationDetailField.WORKSPACE -> "工作区"
            AutomationDetailField.PROVIDER -> "提供商"
            AutomationDetailField.NEXT -> "下次执行"
            AutomationDetailField.RESULT -> "结果"
            AutomationDetailField.MATCHES -> "匹配次数"
            AutomationDetailField.KIND -> "类型"
            AutomationDetailField.WINNER -> "胜出"
        }
        "ja" -> when (field) {
            AutomationDetailField.WORKSPACE -> "ワークスペース"
            AutomationDetailField.PROVIDER -> "プロバイダー"
            AutomationDetailField.NEXT -> "次回実行"
            AutomationDetailField.RESULT -> "結果"
            AutomationDetailField.MATCHES -> "一致数"
            AutomationDetailField.KIND -> "種類"
            AutomationDetailField.WINNER -> "採用"
        }
        else -> when (field) {
            AutomationDetailField.WORKSPACE -> "Workspace"
            AutomationDetailField.PROVIDER -> "Provider"
            AutomationDetailField.NEXT -> "Next"
            AutomationDetailField.RESULT -> "Result"
            AutomationDetailField.MATCHES -> "Matches"
            AutomationDetailField.KIND -> "Kind"
            AutomationDetailField.WINNER -> "Winner"
        }
    }
}

private fun workflowKindLabel(kind: FfiWorkflowKind): String = when (kind) {
    FfiWorkflowKind.BATCH_CSV -> "Batch"
    FfiWorkflowKind.DAG -> "DAG"
    FfiWorkflowKind.BEST_OF_N -> "Best of N"
}

private fun formatCronHuman(cronExpr: String, context: android.content.Context): String {
    val clean = cronExpr.trim()
    val parts = clean.split(WHITESPACE_SPLIT_REGEX)
    if (parts.size != 5) return clean
    val (min, hour, dom, mon, dow) = parts
    if (clean == "*/15 * * * *") return context.getString(R.string.w2_auto_cron_every_15m)
    if (min == "0" && hour == "*" && dom == "*" && mon == "*" && dow == "*") {
        return context.getString(R.string.w2_auto_cron_hourly)
    }
    val minInt = min.toIntOrNull()
    val hourInt = hour.toIntOrNull()
    if (minInt != null && hourInt != null && dom == "*" && mon == "*") {
        val hhmm = String.format(Locale.US, "%02d:%02d", hourInt, minInt)
        if (dow == "*") {
            return context.getString(R.string.w2_auto_cron_daily_time, hhmm)
        }
        if (dow == "1-5") {
            return context.getString(R.string.w2_auto_cron_weekdays_time, hhmm)
        }
    }
    return clean
}

private fun formatCountdownSeconds(totalSecs: Long): String {
    val clamped = totalSecs.coerceAtLeast(0L)
    val h = clamped / 3600L
    val m = (clamped % 3600L) / 60L
    val s = clamped % 60L
    return if (h > 0L) {
        String.format(Locale.US, "%d:%02d:%02d", h, m, s)
    } else {
        String.format(Locale.US, "%02d:%02d", m, s)
    }
}

private fun parseIsoTimestampMs(raw: String?): Long {
    val clean = raw?.trim().orEmpty()
    if (clean.isEmpty()) return 0L
    return runCatching { Instant.parse(clean).toEpochMilli() }
        .recoverCatching { OffsetDateTime.parse(clean).toInstant().toEpochMilli() }
        .getOrDefault(0L)
}

private fun shortRfcTimestamp(raw: String): String {
    val clean = raw.trim()
    return clean.replace('T', ' ').removeSuffix("Z").take(16)
}
