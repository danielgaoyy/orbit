package dev.orbit.android.ui.composer

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.orbit.android.R
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.ui.theme.OrbitChromeTokens
import dev.orbit.android.ui.theme.OrbitGroupedInsetCard
import dev.orbit.android.ui.theme.OrbitHapticTier
import dev.orbit.android.ui.theme.OrbitLucideIcon
import dev.orbit.android.ui.theme.OrbitLucideIcons
import dev.orbit.android.ui.theme.OrbitMenuContextOccupancyRow
import dev.orbit.android.ui.theme.OrbitMotion
import dev.orbit.android.ui.theme.OrbitRadius
import dev.orbit.android.ui.theme.OrbitSpacing
import dev.orbit.android.ui.theme.OrbitTheme
import dev.orbit.android.ui.theme.rememberOrbitHaptics
import dev.orbit.android.ui.theme.rememberReducedMotion
import uniffi.orbit_ffi_uniffi.FfiContextOccupancyBreakdown
import uniffi.orbit_ffi_uniffi.FfiContextOccupancyLevel
import uniffi.orbit_ffi_uniffi.FfiContextSegment
import java.util.Locale
import kotlin.math.roundToInt

private const val CONTEXT_OCCUPANCY_WARNING_THRESHOLD = 70.0
private const val CONTEXT_OCCUPANCY_CRITICAL_THRESHOLD = 90.0

private val CompactCtaContentPadding = PaddingValues(horizontal = OrbitSpacing.lg, vertical = 12.dp)
private val RetryButtonContentPadding = PaddingValues(horizontal = OrbitSpacing.lg, vertical = 12.dp)
private val SummaryCardContentPadding = PaddingValues(OrbitSpacing.lg)
private val StateCardContentPadding = PaddingValues(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.xl)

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

internal fun resolveOccupancySegmentOpacity(category: String): Float =
    when (category.trim().lowercase(Locale.US)) {
        "system_tools", "instructions", "system", "prompt" -> 0.82f
        "rules" -> 0.68f
        "skills" -> 0.54f
        "history", "messages", "conversation" -> 0.44f
        "tool_outputs", "tool_calls", "tools", "mcp" -> 0.30f
        "reasoning" -> 0.20f
        "free" -> 0.12f
        else -> 0.34f
    }

private fun resolveBreakdownLevel(
    occupancy: FfiContextOccupancyBreakdown?,
): ContextOccupancyLevel {
    if (occupancy == null) return ContextOccupancyLevel.NORMAL
    return when (occupancy.level) {
        FfiContextOccupancyLevel.CRITICAL -> ContextOccupancyLevel.CRITICAL
        FfiContextOccupancyLevel.WARNING -> ContextOccupancyLevel.WARNING
        FfiContextOccupancyLevel.NORMAL -> resolveContextOccupancyLevel(occupancy.occupancyPercent)
    }
}

private fun resolveOccupancyFreeTokens(occupancy: FfiContextOccupancyBreakdown): ULong =
    if (occupancy.contextWindowTokens > occupancy.totalUsedTokens) {
        occupancy.contextWindowTokens - occupancy.totalUsedTokens
    } else {
        0uL
    }

@Composable
private fun resolveOccupancySegmentLabel(segment: FfiContextSegment): String =
    when (segment.category.trim().lowercase(Locale.US)) {
        "system_tools" -> segment.label.trim().ifEmpty { "System & tools" }
        "instructions" -> segment.label.trim().ifEmpty { "Instructions" }
        "rules" -> stringResource(R.string.auto_tab_hooks)
        "skills" -> stringResource(R.string.w2_settings_item_skills)
        "history" -> stringResource(R.string.w2_auto_section_history)
        "tool_outputs" -> segment.label.trim().ifEmpty { "Tool outputs" }
        "reasoning" -> segment.label.trim().ifEmpty { "Reasoning" }
        "free" -> segment.label.trim().ifEmpty { "Free" }
        else -> segment.label.trim().ifEmpty { segment.category }
    }

/**
 * Quiet, zero-polling interactive Context Window row inside the `•••` conversation menu (Parity-6).
 * Semantic warning/critical tinting applies strictly inside this menu row and detail sheet —
 * never as a badge dot on the `•••` header button.
 */
@Composable
fun OrbitContextOccupancyMenuRow(
    occupancy: FfiContextOccupancyBreakdown?,
    isLoading: Boolean = false,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val reducedMotion = rememberReducedMotion()
    val validOccupancy = occupancy?.takeIf { it.contextWindowTokens > 0uL }
    val rawPercent = validOccupancy?.occupancyPercent?.takeIf { it.isFinite() } ?: 0.0
    val roundedPercent = rawPercent.roundToInt().coerceIn(0, 100)
    val targetFraction = if (validOccupancy != null) {
        (rawPercent / 100.0).toFloat().coerceIn(0f, 1f)
    } else {
        0f
    }
    val animatedFraction by animateFloatAsState(
        targetValue = targetFraction,
        animationSpec = OrbitMotion.uiSpec(reducedMotion),
        label = "contextOccupancyMenuProgress",
    )
    val level = resolveBreakdownLevel(validOccupancy)
    val toneColor = when {
        validOccupancy == null -> colors.fgMuted
        level == ContextOccupancyLevel.CRITICAL -> colors.dangerRemoved
        level == ContextOccupancyLevel.WARNING -> colors.warning
        else -> colors.primary
    }
    val usageLabel = when {
        validOccupancy != null -> "$roundedPercent%"
        isLoading -> stringResource(R.string.w2_settings_loading)
        else -> "—"
    }
    val tokensSummary = validOccupancy?.let {
        stringResource(
            R.string.context_occupancy_tokens_summary,
            formatCompactTokens(it.totalUsedTokens),
            formatCompactTokens(it.contextWindowTokens),
        )
    }
    val rowModifier = modifier.semantics(mergeDescendants = true) {
        if (tokensSummary != null) {
            stateDescription = tokensSummary
        }
    }

    OrbitMenuContextOccupancyRow(
        title = stringResource(R.string.context_occupancy_sheet_title),
        usageLabel = usageLabel,
        fraction = animatedFraction,
        toneColor = toneColor,
        lucideIconRes = OrbitLucideIcons.BarChart3,
        onClick = onClick,
        modifier = rowModifier,
    )
}

/**
 * Single-modal Context Window breakdown sheet hosted by `OrbitAppShell` (Parity-6).
 * Strictly on-demand with zero background polling timers.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ContextOccupancyDetailSheet(
    occupancy: FfiContextOccupancyBreakdown?,
    agentId: String?,
    isRefreshing: Boolean,
    isCompacting: Boolean,
    onRefresh: () -> Unit,
    onCompact: () -> Unit,
    onDismiss: () -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val reducedMotion = rememberReducedMotion()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    val cleanAgentId = agentId?.trim().orEmpty()
    val hasActiveAgent = cleanAgentId.isNotEmpty()
    val validOccupancy = occupancy?.takeIf {
        it.contextWindowTokens > 0uL &&
            (cleanAgentId.isEmpty() || it.agentId.isBlank() || it.agentId == cleanAgentId)
    }

    val rawPercent = validOccupancy?.occupancyPercent?.takeIf { it.isFinite() } ?: 0.0
    val roundedPercent = rawPercent.roundToInt().coerceIn(0, 100)
    val targetFraction = if (validOccupancy != null) {
        (rawPercent / 100.0).toFloat().coerceIn(0f, 1f)
    } else {
        0f
    }
    val animatedFraction by animateFloatAsState(
        targetValue = targetFraction,
        animationSpec = OrbitMotion.uiSpec(reducedMotion),
        label = "contextOccupancySheetProgress",
    )
    val level = resolveBreakdownLevel(validOccupancy)
    val barColor = when (level) {
        ContextOccupancyLevel.CRITICAL -> colors.dangerRemoved
        ContextOccupancyLevel.WARNING -> colors.warning
        ContextOccupancyLevel.NORMAL -> colors.primary
    }
    val heroPercentColor = when (level) {
        ContextOccupancyLevel.CRITICAL -> colors.dangerRemoved
        ContextOccupancyLevel.WARNING -> colors.warning
        ContextOccupancyLevel.NORMAL -> colors.fgPrimary
    }

    val refreshDesc = stringResource(R.string.nav_refresh)
    val loadingLabel = stringResource(R.string.w2_settings_loading)
    val flatElevation = ButtonDefaults.buttonElevation(
        defaultElevation = 0.dp,
        pressedElevation = 0.dp,
        focusedElevation = 0.dp,
        hoveredElevation = 0.dp,
        disabledElevation = 0.dp,
    )

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = colors.groupedCanvas,
        contentColor = colors.fgPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding(),
        ) {
            // Pinned sheet header
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(
                        start = OrbitSpacing.lg,
                        end = OrbitSpacing.xs,
                        top = OrbitSpacing.xs,
                        bottom = OrbitSpacing.md,
                    ),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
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
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.semantics { heading() },
                    )
                    val modelLabel = validOccupancy?.model?.trim().orEmpty()
                    if (modelLabel.isNotEmpty()) {
                        Text(
                            text = modelLabel,
                            style = typography.code.copy(fontFeatureSettings = "tnum"),
                            color = colors.fgMuted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }

                IconButton(
                    onClick = {
                        haptics.perform(OrbitHapticTier.SELECTION)
                        onRefresh()
                    },
                    enabled = hasActiveAgent && !isRefreshing && !isCompacting,
                    modifier = Modifier
                        .minimumInteractiveComponentSize()
                        .size(OrbitSpacing.touchTarget)
                        .semantics {
                            contentDescription = refreshDesc
                            if (isRefreshing) {
                                stateDescription = loadingLabel
                            }
                        },
                ) {
                    if (isRefreshing) {
                        CircularProgressIndicator(
                            modifier = Modifier.size(16.dp),
                            strokeWidth = 1.8.dp,
                            color = colors.fgSecondary,
                        )
                    } else {
                        OrbitLucideIcon(
                            iconRes = OrbitLucideIcons.RefreshCw,
                            contentDescription = null,
                            tint = if (hasActiveAgent && !isCompacting) {
                                colors.fgSecondary
                            } else {
                                colors.fgMuted.copy(alpha = 0.45f)
                            },
                            size = 16.dp,
                        )
                    }
                }
            }

            // Scrollable middle body for compact phones, landscape, and 1.45x-2.0x font scale
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f, fill = false)
                    .verticalScroll(rememberScrollState())
                    .padding(horizontal = OrbitSpacing.lg),
                verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
            ) {
                if (validOccupancy != null) {
                    val tokensSummary = stringResource(
                        R.string.context_occupancy_tokens_summary,
                        formatCompactTokens(validOccupancy.totalUsedTokens),
                        formatCompactTokens(validOccupancy.contextWindowTokens),
                    )
                    val summaryA11y = stringResource(R.string.context_occupancy_a11y, roundedPercent)

                    // Hero occupancy summary card
                    OrbitGroupedInsetCard(
                        cornerRadius = OrbitRadius.lg,
                        contentPadding = SummaryCardContentPadding,
                        modifier = Modifier.semantics(mergeDescendants = true) {},
                    ) {
                        Column(
                            modifier = Modifier.fillMaxWidth(),
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                        ) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                ) {
                                    if (level == ContextOccupancyLevel.CRITICAL) {
                                        OrbitLucideIcon(
                                            iconRes = OrbitLucideIcons.TriangleAlert,
                                            contentDescription = null,
                                            tint = colors.dangerRemoved,
                                            size = 16.dp,
                                        )
                                    }
                                    Text(
                                        text = "$roundedPercent%",
                                        style = typography.hero.copy(fontFeatureSettings = "tnum"),
                                        color = heroPercentColor,
                                        maxLines = 1,
                                        modifier = Modifier.clearAndSetSemantics {
                                            contentDescription = summaryA11y
                                        },
                                    )
                                }
                                Text(
                                    text = tokensSummary,
                                    style = typography.code.copy(fontFeatureSettings = "tnum"),
                                    color = colors.fgMuted,
                                    maxLines = 2,
                                    overflow = TextOverflow.Ellipsis,
                                    textAlign = TextAlign.End,
                                    modifier = Modifier.weight(1f),
                                )
                            }

                            LinearProgressIndicator(
                                progress = { animatedFraction },
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .height(8.dp)
                                    .clip(CircleShape),
                                color = barColor,
                                trackColor = colors.hairline,
                                strokeCap = StrokeCap.Round,
                                gapSize = 0.dp,
                                drawStopIndicator = {},
                            )

                            if (level != ContextOccupancyLevel.NORMAL) {
                                val noteColor = if (level == ContextOccupancyLevel.CRITICAL) {
                                    colors.dangerRemoved
                                } else {
                                    colors.warning
                                }
                                val noteIcon = if (level == ContextOccupancyLevel.CRITICAL) {
                                    OrbitLucideIcons.TriangleAlert
                                } else {
                                    OrbitLucideIcons.Info
                                }
                                val noteText = if (level == ContextOccupancyLevel.CRITICAL) {
                                    "Context window is nearly full. Compact now to avoid truncation."
                                } else {
                                    "Context window is filling up. Compact soon to keep responses sharp."
                                }
                                val metaLineHeight = with(LocalDensity.current) {
                                    typography.meta.lineHeight.toDp()
                                }
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    verticalAlignment = Alignment.Top,
                                ) {
                                    Box(
                                        modifier = Modifier.height(metaLineHeight),
                                        contentAlignment = Alignment.Center,
                                    ) {
                                        OrbitLucideIcon(
                                            iconRes = noteIcon,
                                            contentDescription = null,
                                            tint = noteColor,
                                            size = 13.dp,
                                        )
                                    }
                                    Text(
                                        text = noteText,
                                        style = typography.meta,
                                        color = noteColor,
                                        modifier = Modifier.weight(1f),
                                    )
                                }
                            }
                        }
                    }

                    // Category segment breakdown card (monochrome tonal scale + dedicated Free row)
                    val usedSegments = remember(validOccupancy.segments) {
                        validOccupancy.segments.filter {
                            !it.category.trim().equals("free", ignoreCase = true) && it.tokens > 0uL
                        }
                    }
                    val freeLabel = remember(validOccupancy.segments) {
                        validOccupancy.segments
                            .firstOrNull { it.category.trim().equals("free", ignoreCase = true) }
                            ?.label
                            ?.trim()
                            ?.takeIf { it.isNotEmpty() }
                            ?: "Free"
                    }
                    val freeTokens = remember(
                        validOccupancy.contextWindowTokens,
                        validOccupancy.totalUsedTokens,
                    ) {
                        resolveOccupancyFreeTokens(validOccupancy)
                    }
                    val freePercent = (100 - roundedPercent).coerceIn(0, 100)

                    OrbitGroupedInsetCard(cornerRadius = OrbitRadius.lg) {
                        if (usedSegments.isEmpty() && freeTokens == 0uL) {
                            Text(
                                text = stringResource(R.string.context_occupancy_breakdown_empty),
                                style = typography.meta,
                                color = colors.fgMuted,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(
                                        horizontal = OrbitSpacing.lg,
                                        vertical = OrbitSpacing.md,
                                    ),
                            )
                        } else {
                            usedSegments.forEachIndexed { idx, seg ->
                                key("${idx}_${seg.category}_${seg.label}") {
                                    val segPercent = seg.percent
                                        .takeIf { it.isFinite() }
                                        ?.roundToInt()
                                        ?.coerceIn(0, 100)
                                        ?: 0
                                    ContextOccupancySegmentRow(
                                        label = resolveOccupancySegmentLabel(seg),
                                        valueText = stringResource(
                                            R.string.context_occupancy_segment_value,
                                            formatCompactTokens(seg.tokens),
                                            segPercent,
                                        ),
                                        dotColor = barColor.copy(
                                            alpha = resolveOccupancySegmentOpacity(seg.category),
                                        ),
                                        dotBorderColor = null,
                                        labelColor = colors.fgPrimary,
                                    )
                                    if (idx < usedSegments.lastIndex || freeTokens > 0uL) {
                                        HorizontalDivider(
                                            thickness = OrbitSpacing.hairline,
                                            color = colors.hairline,
                                            modifier = Modifier.padding(horizontal = OrbitSpacing.lg),
                                        )
                                    }
                                }
                            }
                            if (freeTokens > 0uL) {
                                ContextOccupancySegmentRow(
                                    label = freeLabel,
                                    valueText = stringResource(
                                        R.string.context_occupancy_segment_value,
                                        formatCompactTokens(freeTokens),
                                        freePercent,
                                    ),
                                    dotColor = colors.surfaceRecessed,
                                    dotBorderColor = colors.borderStrong,
                                    labelColor = colors.fgSecondary,
                                )
                            }
                        }
                    }
                } else if (isRefreshing) {
                    OrbitGroupedInsetCard(
                        cornerRadius = OrbitRadius.lg,
                        contentPadding = StateCardContentPadding,
                    ) {
                        Column(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                        ) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(20.dp),
                                strokeWidth = 2.dp,
                                color = colors.fgSecondary,
                            )
                            Text(
                                text = loadingLabel,
                                style = typography.meta,
                                color = colors.fgMuted,
                                maxLines = 1,
                            )
                        }
                    }
                } else {
                    OrbitGroupedInsetCard(
                        cornerRadius = OrbitRadius.lg,
                        contentPadding = StateCardContentPadding,
                    ) {
                        Column(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(OrbitSpacing.md),
                        ) {
                            Text(
                                text = stringResource(R.string.context_occupancy_breakdown_empty),
                                style = typography.subhead,
                                color = colors.fgMuted,
                                textAlign = TextAlign.Center,
                            )
                            OutlinedButton(
                                onClick = {
                                    haptics.perform(OrbitHapticTier.SELECTION)
                                    onRefresh()
                                },
                                enabled = hasActiveAgent && !isCompacting,
                                shape = CircleShape,
                                border = BorderStroke(OrbitSpacing.hairline, colors.borderDefault),
                                colors = ButtonDefaults.outlinedButtonColors(
                                    containerColor = colors.tonalContainer,
                                    contentColor = colors.fgPrimary,
                                    disabledContainerColor = colors.tonalContainer.copy(alpha = 0.55f),
                                    disabledContentColor = colors.fgMuted,
                                ),
                                contentPadding = RetryButtonContentPadding,
                                modifier = Modifier
                                    .minimumInteractiveComponentSize()
                                    .heightIn(min = OrbitSpacing.touchTarget),
                            ) {
                                OrbitLucideIcon(
                                    iconRes = OrbitLucideIcons.RefreshCw,
                                    contentDescription = null,
                                    size = 14.dp,
                                )
                                Spacer(modifier = Modifier.width(6.dp))
                                Text(
                                    text = stringResource(R.string.stage_w1_diagram_retry),
                                    style = typography.subheadMedium,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    }
                }
            }

            // Pinned native Material 3 Compact Context CTA
            val ctaLabel = when {
                isCompacting -> stringResource(R.string.context_occupancy_compacting)
                level == ContextOccupancyLevel.CRITICAL ->
                    stringResource(R.string.context_occupancy_compact_urgent_cta)
                else -> stringResource(R.string.context_occupancy_compact_cta)
            }
            val ctaEnabled = hasActiveAgent && !isCompacting
            val handleCompactClick: () -> Unit = {
                haptics.perform(
                    if (level == ContextOccupancyLevel.CRITICAL) {
                        OrbitHapticTier.WARNING
                    } else {
                        OrbitHapticTier.ACTION
                    },
                )
                onCompact()
            }
            val ctaModifier = Modifier
                .fillMaxWidth()
                .minimumInteractiveComponentSize()
                .heightIn(min = OrbitSpacing.touchTarget)

            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = OrbitSpacing.lg, vertical = OrbitSpacing.md),
            ) {
                when (level) {
                    ContextOccupancyLevel.CRITICAL -> {
                        // Uses colors.onPrimary (#FCFCFE light / #14161D dark) for WCAG AA on dangerRemoved
                        Button(
                            onClick = handleCompactClick,
                            enabled = ctaEnabled,
                            shape = CircleShape,
                            elevation = flatElevation,
                            colors = ButtonDefaults.buttonColors(
                                containerColor = colors.dangerRemoved,
                                contentColor = colors.onPrimary,
                                disabledContainerColor = colors.dangerRemoved.copy(alpha = 0.55f),
                                disabledContentColor = colors.onPrimary.copy(alpha = 0.72f),
                            ),
                            contentPadding = CompactCtaContentPadding,
                            modifier = ctaModifier,
                        ) {
                            CompactCtaContent(
                                label = ctaLabel,
                                isCompacting = isCompacting,
                                spinnerColor = colors.onPrimary,
                            )
                        }
                    }
                    ContextOccupancyLevel.WARNING -> {
                        FilledTonalButton(
                            onClick = handleCompactClick,
                            enabled = ctaEnabled,
                            shape = CircleShape,
                            elevation = flatElevation,
                            border = BorderStroke(
                                OrbitSpacing.hairline,
                                colors.warning.copy(alpha = 0.28f),
                            ),
                            colors = ButtonDefaults.filledTonalButtonColors(
                                containerColor = colors.warningBg,
                                contentColor = colors.warning,
                                disabledContainerColor = colors.warningBg.copy(alpha = 0.55f),
                                disabledContentColor = colors.warning.copy(alpha = 0.72f),
                            ),
                            contentPadding = CompactCtaContentPadding,
                            modifier = ctaModifier,
                        ) {
                            CompactCtaContent(
                                label = ctaLabel,
                                isCompacting = isCompacting,
                                spinnerColor = colors.warning,
                            )
                        }
                    }
                    ContextOccupancyLevel.NORMAL -> {
                        OutlinedButton(
                            onClick = handleCompactClick,
                            enabled = ctaEnabled,
                            shape = CircleShape,
                            border = BorderStroke(OrbitSpacing.hairline, colors.borderDefault),
                            colors = ButtonDefaults.outlinedButtonColors(
                                containerColor = colors.elevated,
                                contentColor = colors.fgPrimary,
                                disabledContainerColor = colors.elevated.copy(alpha = 0.55f),
                                disabledContentColor = colors.fgMuted,
                            ),
                            contentPadding = CompactCtaContentPadding,
                            modifier = ctaModifier,
                        ) {
                            CompactCtaContent(
                                label = ctaLabel,
                                isCompacting = isCompacting,
                                spinnerColor = colors.fgSecondary,
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ContextOccupancySegmentRow(
    label: String,
    valueText: String,
    dotColor: Color,
    dotBorderColor: Color?,
    labelColor: Color,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val firstLineHeight = with(LocalDensity.current) { typography.subhead.lineHeight.toDp() }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) {}
            .padding(
                horizontal = OrbitSpacing.lg,
                vertical = OrbitChromeTokens.MenuRowVerticalPadding,
            ),
        verticalAlignment = Alignment.Top,
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
    ) {
        Box(
            modifier = Modifier.height(firstLineHeight),
            contentAlignment = Alignment.Center,
        ) {
            Box(
                modifier = Modifier
                    .size(8.dp)
                    .clip(CircleShape)
                    .background(dotColor, CircleShape)
                    .then(
                        if (dotBorderColor != null) {
                            Modifier.border(OrbitSpacing.hairline, dotBorderColor, CircleShape)
                        } else {
                            Modifier
                        },
                    ),
            )
        }
        Text(
            text = label,
            style = typography.subhead,
            color = labelColor,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        Box(
            modifier = Modifier.heightIn(min = firstLineHeight),
            contentAlignment = Alignment.CenterEnd,
        ) {
            Text(
                text = valueText,
                style = typography.code.copy(fontFeatureSettings = "tnum"),
                color = colors.fgMuted,
                maxLines = 1,
            )
        }
    }
}

@Composable
private fun CompactCtaContent(
    label: String,
    isCompacting: Boolean,
    spinnerColor: Color,
) {
    val typography = OrbitTheme.typography
    if (isCompacting) {
        CircularProgressIndicator(
            modifier = Modifier.size(15.dp),
            strokeWidth = 1.8.dp,
            color = spinnerColor,
        )
    } else {
        OrbitLucideIcon(
            iconRes = OrbitLucideIcons.FoldVertical,
            contentDescription = null,
            size = 15.dp,
        )
    }
    Spacer(modifier = Modifier.width(OrbitSpacing.sm))
    Text(
        text = label,
        style = typography.subheadSemiBold,
        maxLines = 1,
        overflow = TextOverflow.Ellipsis,
    )
}

@Deprecated(
    message = "Moved to OrbitContextOccupancyMenuRow and ContextOccupancyDetailSheet (Parity-6).",
)
@Suppress("UNUSED_PARAMETER")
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
) = Unit
