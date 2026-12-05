package dev.orbit.android.ui.theme

import androidx.annotation.DrawableRes
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.ProvideTextStyle
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Placeable
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.isSpecified
import androidx.compose.ui.window.PopupProperties

private val OrbitMenuShape = RoundedCornerShape(OrbitRadius.composer) // 20.dp M3 rounded menu container
private val OrbitMenuRowShape = RoundedCornerShape(OrbitRadius.lg)    // 12.dp concentric with 8.dp horizontal inset
private val OrbitMenuRowOuterHorizontalPadding = 8.dp
private val OrbitMenuRowInnerHorizontalPadding = 10.dp
private val OrbitMenuSectionHorizontalPadding = 18.dp                 // aligns flush with 8.dp + 10.dp row content edge
private val OrbitMenuSubtitleMinRowHeight = 56.dp
private val OrbitMenuSubtitleVerticalPadding = 8.dp
private const val OrbitMenuDisabledAlpha = 0.38f

private val LocalOrbitMenuHasNativeScroll = staticCompositionLocalOf { false }

@Composable
fun OrbitCompactDropdownMenu(
    expanded: Boolean,
    onDismissRequest: () -> Unit,
    width: Dp = 252.dp,
    modifier: Modifier = Modifier,
    offset: DpOffset = DpOffset.Zero,
    scrollState: ScrollState = rememberScrollState(),
    maxHeight: Dp = Dp.Unspecified,
    properties: PopupProperties = PopupProperties(focusable = true),
    content: @Composable ColumnScope.() -> Unit,
) {
    val colors = OrbitTheme.colors
    LaunchedEffect(expanded, scrollState) {
        if (expanded && scrollState.value != 0) {
            scrollState.scrollTo(0)
        }
    }
    val menuModifier = modifier
        .width(width)
        .then(if (maxHeight.isSpecified) Modifier.heightIn(max = maxHeight) else Modifier)
    DropdownMenu(
        expanded = expanded,
        onDismissRequest = onDismissRequest,
        modifier = menuModifier,
        offset = offset,
        scrollState = scrollState,
        properties = properties,
        shape = OrbitMenuShape,
        // Maps 1:1 to M3 surfaceContainerHigh (#FFFFFF Light / #272A35 Dark).
        containerColor = colors.surfaceOverlay,
        // Keep tonalElevation at 0.dp so M3 surfaceTint never muddies Light #FFFFFF into gray.
        tonalElevation = MenuDefaults.TonalElevation,
        shadowElevation = if (colors.isDark) MenuDefaults.ShadowElevation else 6.dp,
        border = BorderStroke(OrbitSpacing.hairline, colors.borderDefault),
    ) {
        CompositionLocalProvider(LocalOrbitMenuHasNativeScroll provides true) {
            content()
        }
    }
}

/**
 * Strictly non-interactive menu section header (zero clickable modifier, zero press ripple).
 * Right-aligns [trailing] cleanly (RTL-safe) while preventing long titles from starving trailing
 * metadata at large Android font scales.
 */
@Composable
fun OrbitMenuSectionHeader(
    title: String,
    trailing: String? = null,
    modifier: Modifier = Modifier,
    trailingOverflow: TextOverflow = TextOverflow.MiddleEllipsis,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val trimmedTitle = title.trim()
    val trimmedTrailing = trailing?.trim()?.takeIf { it.isNotEmpty() }
    val headerModifier = modifier
        .fillMaxWidth()
        .padding(horizontal = OrbitMenuSectionHorizontalPadding, vertical = 6.dp)
        .semantics(mergeDescendants = true) {
            heading()
        }

    if (trimmedTrailing == null) {
        Box(
            modifier = headerModifier,
            contentAlignment = Alignment.CenterStart,
        ) {
            Text(
                text = trimmedTitle,
                style = typography.metaMedium,
                color = colors.fgTertiary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    } else {
        Layout(
            modifier = headerModifier,
            content = {
                Text(
                    text = trimmedTitle,
                    style = typography.metaMedium,
                    color = colors.fgTertiary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = trimmedTrailing,
                    style = typography.meta.copy(fontFeatureSettings = "tnum"),
                    color = colors.fgTertiary,
                    maxLines = 1,
                    overflow = trailingOverflow,
                    textAlign = TextAlign.End,
                )
            },
        ) { measurables, constraints ->
            val gapPx = OrbitSpacing.sm.roundToPx()
            val titleMeasurable = measurables.getOrNull(0)
            val trailingMeasurable = measurables.getOrNull(1)
            if (titleMeasurable == null || trailingMeasurable == null) {
                val single = titleMeasurable?.measure(constraints.copy(minWidth = 0, minHeight = 0))
                val width = (single?.width ?: 0).coerceIn(constraints.minWidth, constraints.maxWidth)
                val height = (single?.height ?: 0).coerceIn(constraints.minHeight, constraints.maxHeight)
                layout(width, height) {
                    single?.placeRelative(0, (height - single.height) / 2)
                }
            } else if (!constraints.hasBoundedWidth) {
                val loose = constraints.copy(minWidth = 0, minHeight = 0)
                val titlePlaceable = titleMeasurable.measure(loose)
                val trailingPlaceable = trailingMeasurable.measure(loose)
                val width = (titlePlaceable.width + gapPx + trailingPlaceable.width)
                    .coerceAtLeast(constraints.minWidth)
                val height = maxOf(titlePlaceable.height, trailingPlaceable.height)
                    .coerceIn(constraints.minHeight, constraints.maxHeight)
                layout(width, height) {
                    titlePlaceable.placeRelative(0, (height - titlePlaceable.height) / 2)
                    trailingPlaceable.placeRelative(
                        x = titlePlaceable.width + gapPx,
                        y = (height - trailingPlaceable.height) / 2,
                    )
                }
            } else {
                val totalWidth = constraints.maxWidth
                val available = (totalWidth - gapPx).coerceAtLeast(0)
                val intrinsicHeight = constraints.maxHeight
                val titleNatural = titleMeasurable.maxIntrinsicWidth(intrinsicHeight)
                val trailingNatural = trailingMeasurable.maxIntrinsicWidth(intrinsicHeight)
                val trailingBudget = (available * 0.40f).toInt()
                val titleBudget = (available * 0.60f).toInt()

                val titlePlaceable: Placeable
                val trailingPlaceable: Placeable
                if (titleNatural + trailingNatural <= available) {
                    titlePlaceable = titleMeasurable.measure(
                        constraints.copy(
                            minWidth = 0,
                            maxWidth = (available - trailingNatural).coerceAtLeast(0),
                            minHeight = 0,
                        ),
                    )
                    trailingPlaceable = trailingMeasurable.measure(
                        constraints.copy(
                            minWidth = 0,
                            maxWidth = (available - titlePlaceable.width).coerceAtLeast(0),
                            minHeight = 0,
                        ),
                    )
                } else if (trailingNatural <= trailingBudget) {
                    trailingPlaceable = trailingMeasurable.measure(
                        constraints.copy(minWidth = 0, maxWidth = trailingBudget, minHeight = 0),
                    )
                    titlePlaceable = titleMeasurable.measure(
                        constraints.copy(
                            minWidth = 0,
                            maxWidth = (available - trailingPlaceable.width).coerceAtLeast(0),
                            minHeight = 0,
                        ),
                    )
                } else {
                    titlePlaceable = titleMeasurable.measure(
                        constraints.copy(minWidth = 0, maxWidth = titleBudget, minHeight = 0),
                    )
                    trailingPlaceable = trailingMeasurable.measure(
                        constraints.copy(
                            minWidth = 0,
                            maxWidth = (available - titlePlaceable.width).coerceAtLeast(0),
                            minHeight = 0,
                        ),
                    )
                }

                val height = maxOf(titlePlaceable.height, trailingPlaceable.height)
                    .coerceIn(constraints.minHeight, constraints.maxHeight)
                layout(totalWidth, height) {
                    titlePlaceable.placeRelative(
                        x = 0,
                        y = (height - titlePlaceable.height) / 2,
                    )
                    trailingPlaceable.placeRelative(
                        x = (totalWidth - trailingPlaceable.width).coerceAtLeast(0),
                        y = (height - trailingPlaceable.height) / 2,
                    )
                }
            }
        }
    }
}

/**
 * Strictly non-interactive telemetry/status header for workspace and connection menus (zero
 * clickable modifier, zero press ripple).
 */
@Composable
fun OrbitMenuTelemetryHeader(
    title: String,
    subtitle: String? = null,
    statusDotColor: Color? = null,
    trailingMeta: String? = null,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val trimmedTitle = title.trim()
    val trimmedSubtitle = subtitle?.trim()?.takeIf { it.isNotEmpty() }
    val trimmedTrailingMeta = trailingMeta?.trim()?.takeIf { it.isNotEmpty() }

    Column(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitMenuSectionHorizontalPadding, vertical = 8.dp)
            .semantics(mergeDescendants = true) {
                heading()
            },
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (statusDotColor != null) {
                Box(
                    modifier = Modifier
                        .size(7.dp)
                        .clip(CircleShape)
                        .background(statusDotColor, CircleShape),
                )
            }
            Text(
                text = trimmedTitle,
                style = typography.subheadSemiBold,
                color = colors.fgPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            if (trimmedTrailingMeta != null) {
                Text(
                    text = trimmedTrailingMeta,
                    style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                    color = colors.fgTertiary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (trimmedSubtitle != null) {
            Text(
                text = trimmedSubtitle,
                style = typography.meta.copy(fontFeatureSettings = "tnum"),
                color = colors.fgSecondary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = if (statusDotColor != null) {
                    Modifier.padding(start = 15.dp) // 7.dp status dot + 8.dp row spacing
                } else {
                    Modifier
                },
            )
        }
    }
}

/**
 * Interactive context-occupancy menu row with symmetric vertical padding, Material 3 `48dp+`
 * hit target, tabular numeric usage readout, and a subtle capsule progress track.
 */
@Composable
fun OrbitMenuContextOccupancyRow(
    title: String,
    usageLabel: String,
    fraction: Float,
    toneColor: Color,
    onClick: () -> Unit,
    @DrawableRes lucideIconRes: Int = OrbitLucideIcons.BarChart3,
    subtitle: String? = null,
    enabled: Boolean = true,
    modifier: Modifier = Modifier,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val clampedFraction = if (fraction.isFinite()) fraction.coerceIn(0f, 1f) else 0f
    val trimmedSubtitle = subtitle?.trim()?.takeIf { it.isNotEmpty() }
    val titleColor = if (enabled) colors.fgPrimary else colors.fgPrimary.copy(alpha = OrbitMenuDisabledAlpha)
    val secondaryColor = if (enabled) colors.fgSecondary else colors.fgSecondary.copy(alpha = OrbitMenuDisabledAlpha)
    val effectiveTone = if (enabled) toneColor else toneColor.copy(alpha = OrbitMenuDisabledAlpha)
    val trackColor = if (enabled) colors.borderDefault else colors.borderDefault.copy(alpha = OrbitMenuDisabledAlpha)
    val minHeight = if (trimmedSubtitle == null) OrbitChromeTokens.MenuMinRowHeight else OrbitMenuSubtitleMinRowHeight
    val verticalPadding = if (trimmedSubtitle == null) {
        OrbitChromeTokens.MenuRowVerticalPadding
    } else {
        OrbitMenuSubtitleVerticalPadding
    }

    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitMenuRowOuterHorizontalPadding)
            .clip(OrbitMenuRowShape)
            .clickable(
                enabled = enabled,
                role = Role.Button,
            ) {
                haptics.perform(OrbitHapticTier.SELECTION)
                onClick()
            }
            .heightIn(min = minHeight)
            .padding(horizontal = OrbitMenuRowInnerHorizontalPadding, vertical = verticalPadding),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier.size(OrbitSpacing.iconMd),
            contentAlignment = Alignment.Center,
        ) {
            OrbitLucideIcon(
                iconRes = lucideIconRes,
                contentDescription = null,
                tint = secondaryColor,
                size = OrbitSpacing.iconSm,
            )
        }
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = title,
                    style = typography.subheadMedium,
                    color = titleColor,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                Text(
                    text = usageLabel,
                    style = typography.metaMedium.copy(fontFeatureSettings = "tnum"),
                    color = effectiveTone,
                    maxLines = 1,
                )
            }
            LinearProgressIndicator(
                progress = { clampedFraction },
                modifier = Modifier
                    .fillMaxWidth()
                    .height(4.dp)
                    .clip(CircleShape),
                color = effectiveTone,
                trackColor = trackColor,
                strokeCap = StrokeCap.Round,
                gapSize = 0.dp,
                drawStopIndicator = {},
            )
            if (trimmedSubtitle != null) {
                Text(
                    text = trimmedSubtitle,
                    style = typography.meta.copy(fontFeatureSettings = "tnum"),
                    color = secondaryColor,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

/**
 * Vertical item group inside a menu. Inside [OrbitCompactDropdownMenu], Material 3's [DropdownMenu]
 * already wraps content in a single native `verticalScroll(scrollState)`, so [enableInnerScroll]
 * defaults to `false` to prevent nested `verticalScroll` contention. Prefer passing `maxHeight`
 * directly to [OrbitCompactDropdownMenu].
 */
@Composable
fun OrbitMenuScrollContainer(
    maxHeight: Dp = 240.dp,
    modifier: Modifier = Modifier,
    enableInnerScroll: Boolean = !LocalOrbitMenuHasNativeScroll.current,
    content: @Composable ColumnScope.() -> Unit,
) {
    val scrollModifier = if (enableInnerScroll) {
        Modifier
            .heightIn(max = maxHeight)
            .verticalScroll(rememberScrollState())
    } else {
        Modifier
    }
    Column(
        modifier = modifier
            .fillMaxWidth()
            .then(scrollModifier),
        verticalArrangement = Arrangement.spacedBy(2.dp),
        content = content,
    )
}

@Composable
fun OrbitMenuOptionRow(
    title: String,
    selected: Boolean,
    onClick: () -> Unit,
    subtitle: String? = null,
    icon: ImageVector? = null,
    @DrawableRes lucideIconRes: Int? = null,
    leading: (@Composable () -> Unit)? = null,
    trailingBadge: (@Composable () -> Unit)? = null,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    role: Role = Role.RadioButton,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val trimmedSubtitle = subtitle?.trim()?.takeIf { it.isNotEmpty() }
    val minHeight = if (trimmedSubtitle == null) OrbitChromeTokens.MenuMinRowHeight else OrbitMenuSubtitleMinRowHeight
    val verticalPadding = if (trimmedSubtitle == null) {
        OrbitChromeTokens.MenuRowVerticalPadding
    } else {
        OrbitMenuSubtitleVerticalPadding
    }
    val titleColor = if (enabled) colors.fgPrimary else colors.fgPrimary.copy(alpha = OrbitMenuDisabledAlpha)
    val subtitleColor = if (enabled) colors.fgSecondary else colors.fgSecondary.copy(alpha = OrbitMenuDisabledAlpha)
    val baseIconTint = if (selected) colors.fgPrimary else colors.fgSecondary
    val iconTint = if (enabled) baseIconTint else baseIconTint.copy(alpha = OrbitMenuDisabledAlpha)
    val checkTint = if (enabled) colors.primary else colors.primary.copy(alpha = OrbitMenuDisabledAlpha)
    val slotAlpha = if (enabled) 1f else OrbitMenuDisabledAlpha

    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitMenuRowOuterHorizontalPadding)
            .clip(OrbitMenuRowShape)
            .background(if (selected) colors.subtleFill else Color.Transparent, OrbitMenuRowShape)
            .selectable(
                selected = selected,
                enabled = enabled,
                role = role,
                onClick = {
                    haptics.perform(OrbitHapticTier.SELECTION)
                    onClick()
                },
            )
            .heightIn(min = minHeight)
            .padding(horizontal = OrbitMenuRowInnerHorizontalPadding, vertical = verticalPadding),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (leading != null) {
            Box(
                modifier = Modifier
                    .size(OrbitSpacing.iconMd)
                    .alpha(slotAlpha),
                contentAlignment = Alignment.Center,
            ) {
                leading()
            }
        } else if (lucideIconRes != null) {
            Box(
                modifier = Modifier.size(OrbitSpacing.iconMd),
                contentAlignment = Alignment.Center,
            ) {
                OrbitLucideIcon(
                    iconRes = lucideIconRes,
                    contentDescription = null,
                    tint = iconTint,
                    size = OrbitSpacing.iconSm,
                )
            }
        } else if (icon != null) {
            Box(
                modifier = Modifier.size(OrbitSpacing.iconMd),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = icon,
                    contentDescription = null,
                    tint = iconTint,
                    modifier = Modifier.size(OrbitSpacing.iconSm),
                )
            }
        }

        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                style = if (selected) typography.subheadSemiBold else typography.subheadMedium,
                color = titleColor,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (trimmedSubtitle != null) {
                Text(
                    text = trimmedSubtitle,
                    style = typography.meta.copy(fontFeatureSettings = "tnum"),
                    color = subtitleColor,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        if (trailingBadge != null) {
            Box(
                modifier = Modifier.alpha(slotAlpha),
                contentAlignment = Alignment.Center,
            ) {
                ProvideTextStyle(typography.metaSemiBold.copy(fontFeatureSettings = "tnum")) {
                    trailingBadge()
                }
            }
        }

        if (selected) {
            OrbitLucideIcon(
                iconRes = OrbitLucideIcons.Check,
                contentDescription = null,
                tint = checkTint,
                size = 15.dp,
            )
        }
    }
}

@Composable
fun OrbitMenuActionRow(
    title: String,
    icon: ImageVector,
    onClick: () -> Unit,
    isDestructive: Boolean = false,
    modifier: Modifier = Modifier,
    subtitle: String? = null,
    enabled: Boolean = true,
    trailingBadge: (@Composable () -> Unit)? = null,
) {
    OrbitMenuActionRowLayout(
        title = title,
        subtitle = subtitle,
        isDestructive = isDestructive,
        enabled = enabled,
        onClick = onClick,
        trailingBadge = trailingBadge,
        modifier = modifier,
        leadingIcon = { iconTint ->
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = iconTint,
                modifier = Modifier.size(OrbitSpacing.iconSm),
            )
        },
    )
}

@Composable
fun OrbitMenuActionRow(
    title: String,
    @DrawableRes lucideIconRes: Int,
    onClick: () -> Unit,
    subtitle: String? = null,
    isDestructive: Boolean = false,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    trailingBadge: (@Composable () -> Unit)? = null,
) {
    OrbitMenuActionRowLayout(
        title = title,
        subtitle = subtitle,
        isDestructive = isDestructive,
        enabled = enabled,
        onClick = onClick,
        trailingBadge = trailingBadge,
        modifier = modifier,
        leadingIcon = { iconTint ->
            OrbitLucideIcon(
                iconRes = lucideIconRes,
                contentDescription = null,
                tint = iconTint,
                size = OrbitSpacing.iconSm,
            )
        },
    )
}

@Composable
private fun OrbitMenuActionRowLayout(
    title: String,
    subtitle: String?,
    isDestructive: Boolean,
    enabled: Boolean,
    onClick: () -> Unit,
    trailingBadge: (@Composable () -> Unit)?,
    modifier: Modifier,
    leadingIcon: @Composable (iconTint: Color) -> Unit,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    val haptics = rememberOrbitHaptics()
    val trimmedSubtitle = subtitle?.trim()?.takeIf { it.isNotEmpty() }
    val baseFg = if (isDestructive) colors.dangerRemoved else colors.fgPrimary
    val baseIconTint = if (isDestructive) colors.dangerRemoved else colors.fgSecondary
    val fg = if (enabled) baseFg else baseFg.copy(alpha = OrbitMenuDisabledAlpha)
    val iconTint = if (enabled) baseIconTint else baseIconTint.copy(alpha = OrbitMenuDisabledAlpha)
    val subtitleColor = if (enabled) colors.fgSecondary else colors.fgSecondary.copy(alpha = OrbitMenuDisabledAlpha)
    val slotAlpha = if (enabled) 1f else OrbitMenuDisabledAlpha
    val minHeight = if (trimmedSubtitle == null) OrbitChromeTokens.MenuMinRowHeight else OrbitMenuSubtitleMinRowHeight
    val verticalPadding = if (trimmedSubtitle == null) {
        OrbitChromeTokens.MenuRowVerticalPadding
    } else {
        OrbitMenuSubtitleVerticalPadding
    }

    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitMenuRowOuterHorizontalPadding)
            .clip(OrbitMenuRowShape)
            .clickable(
                enabled = enabled,
                role = Role.Button,
            ) {
                haptics.perform(if (isDestructive) OrbitHapticTier.WARNING else OrbitHapticTier.SELECTION)
                onClick()
            }
            .heightIn(min = minHeight)
            .padding(horizontal = OrbitMenuRowInnerHorizontalPadding, vertical = verticalPadding),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier.size(OrbitSpacing.iconMd),
            contentAlignment = Alignment.Center,
        ) {
            leadingIcon(iconTint)
        }
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                style = if (isDestructive) typography.subheadSemiBold else typography.subheadMedium,
                color = fg,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (trimmedSubtitle != null) {
                Text(
                    text = trimmedSubtitle,
                    style = typography.meta.copy(fontFeatureSettings = "tnum"),
                    color = subtitleColor,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (trailingBadge != null) {
            Box(
                modifier = Modifier.alpha(slotAlpha),
                contentAlignment = Alignment.Center,
            ) {
                ProvideTextStyle(typography.metaSemiBold.copy(fontFeatureSettings = "tnum")) {
                    trailingBadge()
                }
            }
        }
    }
}

@Composable
fun OrbitMenuDivider(modifier: Modifier = Modifier) {
    HorizontalDivider(
        thickness = OrbitSpacing.hairline,
        color = OrbitTheme.colors.hairline,
        modifier = modifier.padding(
            horizontal = OrbitMenuSectionHorizontalPadding,
            vertical = OrbitSpacing.xs,
        ),
    )
}
