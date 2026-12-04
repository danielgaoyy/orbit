package dev.orbit.android.ui.composer

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.store.OrbitScopedOutcome
import dev.orbit.android.store.compactAgentContextScoped
import dev.orbit.android.store.fetchContextOccupancy
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import uniffi.orbit_ffi_uniffi.FfiContextOccupancyBreakdown
import uniffi.orbit_ffi_uniffi.FfiContextOccupancyLevel
import java.util.Locale
import kotlin.math.roundToInt

private const val CONTEXT_OCCUPANCY_WARNING_THRESHOLD = 70.0
private const val CONTEXT_OCCUPANCY_CRITICAL_THRESHOLD = 90.0
private const val CONTEXT_OCCUPANCY_POLL_INTERVAL_MS = 20_000L

internal enum class ContextOccupancyLevel {
    NORMAL,
    WARNING,
    CRITICAL,
}

internal fun resolveContextOccupancyLevel(rawPercent: Double): ContextOccupancyLevel {
    if (!rawPercent.isFinite()) return ContextOccupancyLevel.NORMAL
    return when {
        rawPercent >= CONTEXT_OCCUPANCY_CRITICAL_THRESHOLD -> ContextOccupancyLevel.CRITICAL
        rawPercent >= CONTEXT_OCCUPANCY_WARNING_THRESHOLD -> ContextOccupancyLevel.WARNING
        else -> ContextOccupancyLevel.NORMAL
    }
}

internal fun formatCompactTokens(tokens: ULong): String {
    val value = tokens.toDouble()
    return when {
        tokens >= 1_000_000uL -> String.format(Locale.US, "%.1fM", value / 1_000_000.0)
        tokens >= 1_000uL -> String.format(Locale.US, "%.1fk", value / 1_000.0)
        else -> tokens.toString()
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ContextOccupancyPill(
    store: OrbitAndroidStore?,
    hostId: String?,
    agentId: String?,
    model: String?,
    isBusy: Boolean,
    isNewSession: Boolean,
    isPersonalAgent: Boolean = false,
    modifier: Modifier = Modifier,
) {
    val cleanHost = hostId?.trim().orEmpty()
    val cleanAgent = agentId?.trim().orEmpty()
    if (store == null || isNewSession || isPersonalAgent || cleanHost.isEmpty() || cleanAgent.isEmpty()) {
        return
    }

    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = LocalHapticFeedback.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()

    var occupancy by remember(cleanHost, cleanAgent) {
        mutableStateOf<FfiContextOccupancyBreakdown?>(null)
    }
    var showBreakdownSheet by remember(cleanHost, cleanAgent) {
        mutableStateOf(false)
    }
    var isCompacting by remember(cleanHost, cleanAgent) {
        mutableStateOf(false)
    }

    suspend fun refreshOccupancy() {
        val outcome = store.fetchContextOccupancy(hostId = cleanHost, agentId = cleanAgent)
        if (outcome is OrbitScopedOutcome.Success && outcome.value.agentId == cleanAgent) {
            occupancy = outcome.value
        }
    }

    // Key ONLY on (host, agent, model, isBusy) so streaming stageRevision deltas never spam RPCs (`P1-5`).
    // Refreshes on initial load, host/agent/model change, busy->idle post-turn transition, and every 20s while busy.
    LaunchedEffect(cleanHost, cleanAgent, model, isBusy) {
        refreshOccupancy()
        if (!isBusy) return@LaunchedEffect
        while (true) {
            delay(CONTEXT_OCCUPANCY_POLL_INTERVAL_MS)
            refreshOccupancy()
        }
    }

    val current = occupancy
    if (current == null || current.contextWindowTokens == 0uL) return

    val rawPercent = current.occupancyPercent.takeIf { it.isFinite() } ?: 0.0
    val roundedPercent = rawPercent.roundToInt().coerceIn(0, 100)
    val fraction = (rawPercent / 100.0).toFloat().coerceIn(0f, 1f)
    val level = when (current.level) {
        FfiContextOccupancyLevel.CRITICAL -> ContextOccupancyLevel.CRITICAL
        FfiContextOccupancyLevel.WARNING -> ContextOccupancyLevel.WARNING
        FfiContextOccupancyLevel.NORMAL -> ContextOccupancyLevel.NORMAL
    }

    val toneColor = when (level) {
        ContextOccupancyLevel.CRITICAL -> colors.dangerRemoved
        ContextOccupancyLevel.WARNING -> colors.warning
        ContextOccupancyLevel.NORMAL -> colors.fgSecondary
    }
    val pillBgColor = when (level) {
        ContextOccupancyLevel.CRITICAL -> colors.dangerRemoved.copy(alpha = 0.14f)
        ContextOccupancyLevel.WARNING -> colors.warning.copy(alpha = 0.15f)
        ContextOccupancyLevel.NORMAL -> colors.subtleFill
    }
    val pillBorderColor = when (level) {
        ContextOccupancyLevel.CRITICAL -> colors.dangerRemoved.copy(alpha = 0.38f)
        ContextOccupancyLevel.WARNING -> colors.warning.copy(alpha = 0.38f)
        ContextOccupancyLevel.NORMAL -> colors.hairline
    }

    val pillShape = RoundedCornerShape(10.dp)
    val pillA11y = stringResource(R.string.context_occupancy_a11y, roundedPercent)

    // Unified 32.dp visual height centered inside 48.dp touch target (H-31)
    Box(
        modifier = modifier
            .minimumInteractiveComponentSize()
            .height(48.dp)
            .clip(pillShape)
            .semantics {
                contentDescription = pillA11y
                role = Role.Button
            }
            .clickable {
                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                showBreakdownSheet = true
                scope.launch { refreshOccupancy() }
            },
        contentAlignment = Alignment.Center,
    ) {
        Row(
            modifier = Modifier
                .height(32.dp)
                .clip(pillShape)
                .background(pillBgColor, pillShape)
                .border(OrbitSpacing.hairline, pillBorderColor, pillShape)
                .padding(horizontal = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            ContextOccupancyRing(
                fraction = fraction,
                progressColor = toneColor,
                trackColor = colors.borderDefault,
                modifier = Modifier.size(13.dp),
            )
            Text(
                text = "$roundedPercent%",
                style = typography.metaMedium,
                color = toneColor,
                maxLines = 1,
            )
        }
    }

    if (showBreakdownSheet) {
        val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        ModalBottomSheet(
            onDismissRequest = { showBreakdownSheet = false },
            sheetState = sheetState,
            containerColor = colors.elevated,
            contentColor = colors.fgPrimary,
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .navigationBarsPadding()
                    .padding(horizontal = OrbitSpacing.lg)
                    .padding(bottom = OrbitSpacing.lg),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
            ) {
                // Header
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        Text(
                            text = stringResource(R.string.context_occupancy_sheet_title),
                            style = typography.title,
                            color = colors.fgPrimary,
                        )
                        if (current.model.isNotBlank()) {
                            Text(
                                text = current.model,
                                style = typography.meta,
                                color = colors.fgMuted,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }

                    Row(
                        modifier = Modifier
                            .clip(CircleShape)
                            .background(pillBgColor, CircleShape)
                            .border(OrbitSpacing.hairline, pillBorderColor, CircleShape)
                            .padding(horizontal = 10.dp, vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        if (level == ContextOccupancyLevel.CRITICAL) {
                            OrbitLucideIcon(
                                iconRes = OrbitLucideIcons.TriangleAlert,
                                contentDescription = null,
                                tint = toneColor,
                                size = 12.dp,
                            )
                        }
                        Text(
                            text = "$roundedPercent%",
                            style = typography.codeMedium,
                            color = toneColor,
                            maxLines = 1,
                        )
                    }
                }

                // Linear occupancy bar + token summary
                Column(
                    modifier = Modifier.fillMaxWidth(),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(8.dp)
                            .clip(CircleShape)
                            .background(colors.surfaceRecessed, CircleShape),
                    ) {
                        if (fraction > 0f) {
                            Box(
                                modifier = Modifier
                                    .fillMaxWidth(fraction.coerceAtLeast(0.02f))
                                    .height(8.dp)
                                    .clip(CircleShape)
                                    .background(toneColor, CircleShape),
                            )
                        }
                    }

                    Text(
                        text = stringResource(
                            R.string.context_occupancy_tokens_summary,
                            formatCompactTokens(current.totalUsedTokens),
                            formatCompactTokens(current.contextWindowTokens),
                        ),
                        style = typography.code,
                        color = colors.fgMuted,
                    )
                }

                // Segments Breakdown Inset Card
                val listShape = RoundedCornerShape(OrbitRadius.lg + 2.dp)
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(listShape)
                        .background(colors.canvas, listShape)
                        .border(OrbitSpacing.hairline, colors.hairline, listShape)
                        .padding(vertical = OrbitSpacing.xs),
                ) {
                    if (current.segments.isEmpty()) {
                        Text(
                            text = stringResource(R.string.context_occupancy_breakdown_empty),
                            style = typography.meta,
                            color = colors.fgMuted,
                            modifier = Modifier.padding(horizontal = OrbitSpacing.md, vertical = OrbitSpacing.sm),
                        )
                    } else {
                        current.segments.forEachIndexed { idx, seg ->
                            val dotColor = segmentCategoryColor(seg.category)
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = OrbitSpacing.md, vertical = 9.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(7.dp)
                                        .clip(CircleShape)
                                        .background(dotColor, CircleShape),
                                )
                                Text(
                                    text = seg.label,
                                    style = typography.subhead,
                                    color = colors.fgPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f),
                                )
                                Text(
                                    text = stringResource(
                                        R.string.context_occupancy_segment_value,
                                        formatCompactTokens(seg.tokens),
                                        seg.percent.takeIf { it.isFinite() }?.roundToInt()?.coerceIn(0, 100) ?: 0,
                                    ),
                                    style = typography.code,
                                    color = colors.fgMuted,
                                    maxLines = 1,
                                )
                            }
                            if (idx < current.segments.lastIndex) {
                                HorizontalDivider(
                                    thickness = OrbitSpacing.hairline,
                                    color = colors.hairline,
                                    modifier = Modifier.padding(horizontal = OrbitSpacing.md),
                                )
                            }
                        }
                    }
                }

                // One-tap Compact Context CTA
                val ctaBg = when (level) {
                    ContextOccupancyLevel.CRITICAL -> colors.dangerRemoved
                    ContextOccupancyLevel.WARNING -> colors.primary
                    ContextOccupancyLevel.NORMAL -> colors.subtleFill
                }
                val ctaFg = when (level) {
                    ContextOccupancyLevel.CRITICAL -> Color.White
                    ContextOccupancyLevel.WARNING -> colors.onPrimary
                    ContextOccupancyLevel.NORMAL -> colors.fgPrimary
                }
                val ctaBorder = if (level == ContextOccupancyLevel.NORMAL) colors.borderDefault else null
                val ctaLabel = when {
                    isCompacting -> stringResource(R.string.context_occupancy_compacting)
                    level == ContextOccupancyLevel.CRITICAL -> stringResource(R.string.context_occupancy_compact_urgent_cta)
                    else -> stringResource(R.string.context_occupancy_compact_cta)
                }

                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(44.dp)
                        .clip(CircleShape)
                        .background(ctaBg, CircleShape)
                        .then(
                            if (ctaBorder != null) {
                                Modifier.border(OrbitSpacing.hairline, ctaBorder, CircleShape)
                            } else {
                                Modifier
                            }
                        )
                        .clickable(enabled = !isCompacting) {
                            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                            isCompacting = true
                            scope.launch {
                                val outcome = try {
                                    store.compactAgentContextScoped(
                                        hostId = cleanHost,
                                        agentId = cleanAgent,
                                    )
                                } finally {
                                    isCompacting = false
                                }
                                when (outcome) {
                                    is OrbitScopedOutcome.Success -> {
                                        showBreakdownSheet = false
                                        store.showToast(
                                            context.getString(R.string.context_occupancy_compact_started_toast)
                                        )
                                        delay(800L)
                                        refreshOccupancy()
                                    }
                                    is OrbitScopedOutcome.Failure -> {
                                        store.showToast(outcome.message)
                                    }
                                    OrbitScopedOutcome.Stale -> {
                                        showBreakdownSheet = false
                                    }
                                }
                            }
                        },
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
                ) {
                    if (isCompacting) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(15.dp),
                            strokeWidth = 1.8.dp,
                            color = ctaFg,
                        )
                    } else {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.FoldVertical,
                            contentDescription = null,
                            tint = ctaFg,
                            size = 15.dp,
                        )
                    }
                    Text(
                        text = ctaLabel,
                        style = typography.subheadSemiBold,
                        color = ctaFg,
                        maxLines = 1,
                    )
                }
            }
        }
    }
}

@Composable
private fun ContextOccupancyRing(
    fraction: Float,
    progressColor: Color,
    trackColor: Color,
    modifier: Modifier = Modifier,
) {
    Canvas(modifier = modifier) {
        val strokePx = 1.8.dp.toPx()
        val inset = strokePx / 2f
        val diameter = (size.minDimension - strokePx).coerceAtLeast(1f)
        val topLeft = Offset(inset, inset)
        val arcSize = Size(diameter, diameter)
        val style = Stroke(width = strokePx, cap = StrokeCap.Round)
        drawArc(
            color = trackColor,
            startAngle = 0f,
            sweepAngle = 360f,
            useCenter = false,
            topLeft = topLeft,
            size = arcSize,
            style = style,
        )
        if (fraction > 0f) {
            drawArc(
                color = progressColor,
                startAngle = -90f,
                sweepAngle = (360f * fraction).coerceIn(8f, 360f),
                useCenter = false,
                topLeft = topLeft,
                size = arcSize,
                style = style,
            )
        }
    }
}

@Composable
private fun segmentCategoryColor(category: String): Color {
    val colors = OrbitTheme.colors
    return when (category.trim().lowercase(Locale.US)) {
        "system", "instructions", "prompt" -> colors.fgTertiary
        "tools", "mcp", "tool_outputs", "tool_calls" -> colors.info
        "files", "attachments", "context" -> colors.warning
        "messages", "history", "conversation" -> colors.primary
        else -> colors.fgMuted
    }
}
