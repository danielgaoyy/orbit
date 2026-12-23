package dev.orbit.android.ui.theme

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.os.Build
import android.view.HapticFeedbackConstants
import android.view.View
import androidx.annotation.DrawableRes
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.indication
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.graphics.drawscope.withTransform
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.graphics.vector.path
import androidx.compose.ui.hapticfeedback.HapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.PointerEvent
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerInputChange
import androidx.compose.ui.node.CompositionLocalConsumerModifierNode
import androidx.compose.ui.node.ModifierNodeElement
import androidx.compose.ui.node.PointerInputModifierNode
import androidx.compose.ui.node.currentValueOf
import androidx.compose.ui.platform.InspectorInfo
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalViewConfiguration
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.view.WindowCompat
import dev.orbit.android.ui.shell.OrbitDrawerGestureArbitration
import dev.orbit.android.ui.shell.OrbitDrawerPanLock
import kotlin.math.abs
import uniffi.orbit_ffi_uniffi.FfiProviderKind

enum class OrbitAppearanceMode(
    val label: String,
) {
    SYSTEM("System"),
    LIGHT("Light"),
    DARK("Dark");

    companion object {
        fun fromStorage(raw: String?): OrbitAppearanceMode =
            when (raw?.trim()?.uppercase()) {
                "LIGHT" -> LIGHT
                "DARK", "GRAPHITE", "OLED", "BLACK" -> DARK
                else -> SYSTEM
            }
    }
}

/**
 * STRICT INTEGER TYPOGRAPHY SCALE aligned with `docs/design/desktop-design-system.md`:
 * - hero:    24sp / 30sp (-0.45sp tracking) — calm overview / empty-state hero
 * - title:   18sp / 24sp (-0.30sp tracking) — sheet headers & section anchors
 * - body:    15sp / 24sp                    — T1 Reading prose & composer input
 * - subhead: 13sp / 19sp                    — T2 Interface controls, rows, traces
 * - meta:    11sp / 15sp (tnum)             — T3 Meta timestamps, badges, eyebrows
 * - code:    12sp / 18sp (Monospace, tnum)  — Code blocks, diffs, PTY terminal
 */
@Immutable
data class OrbitTypographyScale(
    val hero: TextStyle = TextStyle(
        fontSize = 24.sp,
        fontWeight = FontWeight.SemiBold,
        lineHeight = 30.sp,
        letterSpacing = (-0.45).sp,
    ),
    val title: TextStyle = TextStyle(
        fontSize = 18.sp,
        fontWeight = FontWeight.SemiBold,
        lineHeight = 24.sp,
        letterSpacing = (-0.3).sp,
    ),
    val body: TextStyle = TextStyle(
        fontSize = 15.sp,
        fontWeight = FontWeight.Normal,
        lineHeight = 24.sp,
    ),
    val bodyMedium: TextStyle = TextStyle(
        fontSize = 15.sp,
        fontWeight = FontWeight.Medium,
        lineHeight = 24.sp,
    ),
    val bodySemiBold: TextStyle = TextStyle(
        fontSize = 15.sp,
        fontWeight = FontWeight.SemiBold,
        lineHeight = 24.sp,
    ),
    val subhead: TextStyle = TextStyle(
        fontSize = 13.sp,
        fontWeight = FontWeight.Normal,
        lineHeight = 19.sp,
    ),
    val subheadMedium: TextStyle = TextStyle(
        fontSize = 13.sp,
        fontWeight = FontWeight.Medium,
        lineHeight = 19.sp,
    ),
    val subheadSemiBold: TextStyle = TextStyle(
        fontSize = 13.sp,
        fontWeight = FontWeight.SemiBold,
        lineHeight = 19.sp,
    ),
    val subheadTabular: TextStyle = TextStyle(
        fontSize = 13.sp,
        fontWeight = FontWeight.Medium,
        lineHeight = 19.sp,
        fontFeatureSettings = "tnum",
    ),
    val meta: TextStyle = TextStyle(
        fontSize = 11.sp,
        fontWeight = FontWeight.Normal,
        lineHeight = 15.sp,
        fontFeatureSettings = "tnum",
    ),
    val metaMedium: TextStyle = TextStyle(
        fontSize = 11.sp,
        fontWeight = FontWeight.Medium,
        lineHeight = 15.sp,
        fontFeatureSettings = "tnum",
    ),
    val metaSemiBold: TextStyle = TextStyle(
        fontSize = 11.sp,
        fontWeight = FontWeight.SemiBold,
        lineHeight = 15.sp,
        fontFeatureSettings = "tnum",
    ),
    val code: TextStyle = TextStyle(
        fontSize = 12.sp,
        fontWeight = FontWeight.Normal,
        lineHeight = 18.sp,
        fontFamily = FontFamily.Monospace,
        fontFeatureSettings = "tnum",
    ),
    val codeMedium: TextStyle = TextStyle(
        fontSize = 12.sp,
        fontWeight = FontWeight.Medium,
        lineHeight = 18.sp,
        fontFamily = FontFamily.Monospace,
        fontFeatureSettings = "tnum",
    ),
)

val OrbitTypography = OrbitTypographyScale()

/**
 * STRICT 4dp SPATIAL GRID (4 / 8 / 12 / 16 / 20 / 24 / 32).
 */
object OrbitSpacing {
    val hairline = 0.5.dp
    val xs = 4.dp
    val sm = 8.dp
    val md = 12.dp
    val lg = 16.dp
    val section = 20.dp
    val xl = 24.dp
    val xxl = 32.dp
    val touchTarget = 48.dp
    val topBarHeight = 52.dp
    val iconSm = 16.dp
    val iconMd = 18.dp
}

/**
 * Concentric radius scale matching Desktop (`4 / 6 / 8 / 12 / 16 / 20`).
 */
object OrbitRadius {
    val xs = 4.dp
    val sm = 6.dp
    val md = 8.dp
    val lg = 12.dp
    val xl = 16.dp
    val composer = 20.dp
}

/**
 * Shared floating top-bar & menu geometry aligned 0dp between main header and sidebar search row.
 */
object OrbitChromeTokens {
    val TopBarHeight = 48.dp        // shared 0dp-aligned bar height (main header & sidebar search row!)
    val TopBarVerticalPadding = 6.dp
    val TopBarTotalHeight = 60.dp   // 48 + 6*2
    val ChromeButtonVisualSize = 40.dp
    val ChromeButtonHitTarget = 48.dp // Material 3 48dp touch target
    val MenuMinRowHeight = 48.dp
    val MenuRowVerticalPadding = 10.dp
}

/**
 * Token-counted horizontal scroll lock coordinating nested scrollable regions
 * (code blocks, tables, diffs, chip strips) with `ModalNavigationDrawer` gestures.
 */
@Stable
class OrbitDrawerGestureLockState {
    private var nextToken: Int = 1
    private val activeTokens = HashSet<Int>()
    private var locked by mutableStateOf(false)

    val isLockedByHorizontalScroll: Boolean
        get() = locked

    fun acquireLock(): Int {
        var candidate = nextToken
        while (candidate <= 0 || activeTokens.contains(candidate)) {
            candidate = if (candidate == Int.MAX_VALUE) 1 else candidate + 1
        }
        nextToken = if (candidate == Int.MAX_VALUE) 1 else candidate + 1
        activeTokens.add(candidate)
        if (!locked) {
            locked = true
        }
        return candidate
    }

    fun releaseLock(token: Int) {
        if (token > 0 && activeTokens.remove(token) && activeTokens.isEmpty() && locked) {
            locked = false
        }
    }

    fun clearAllLocks() {
        if (activeTokens.isNotEmpty()) {
            activeTokens.clear()
        }
        if (locked) {
            locked = false
        }
    }
}

val LocalOrbitDrawerGestureLock = staticCompositionLocalOf<OrbitDrawerGestureLockState?> { null }

/**
 * Observes raw pointer events at [PointerEventPass.Initial] without consuming them and
 * updates [LocalOrbitDrawerGestureLock] via [OrbitDrawerGestureArbitration] so mid-scroll
 * pans and reversals never accidentally open or close the navigation drawer.
 */
fun Modifier.orbitHorizontalScrollDrawerArbitration(
    scrollState: ScrollState,
    isForDrawerClose: Boolean = false,
): Modifier = this.then(
    OrbitDrawerArbitrationElement(
        scrollState = scrollState,
        lazyListState = null,
        isForDrawerClose = isForDrawerClose,
    ),
)

/**
 * Observes raw pointer events at [PointerEventPass.Initial] without consuming them and
 * updates [LocalOrbitDrawerGestureLock] via [OrbitDrawerGestureArbitration] for a [LazyListState].
 */
fun Modifier.orbitHorizontalScrollDrawerArbitration(
    lazyListState: LazyListState,
    isForDrawerClose: Boolean = false,
): Modifier = this.then(
    OrbitDrawerArbitrationElement(
        scrollState = null,
        lazyListState = lazyListState,
        isForDrawerClose = isForDrawerClose,
    ),
)

private data class OrbitDrawerArbitrationElement(
    val scrollState: ScrollState?,
    val lazyListState: LazyListState?,
    val isForDrawerClose: Boolean,
) : ModifierNodeElement<OrbitDrawerArbitrationNode>() {
    override fun create(): OrbitDrawerArbitrationNode = OrbitDrawerArbitrationNode(
        scrollState = scrollState,
        lazyListState = lazyListState,
        isForDrawerClose = isForDrawerClose,
    )

    override fun update(node: OrbitDrawerArbitrationNode) {
        val stateChanged = node.scrollState !== scrollState ||
            node.lazyListState !== lazyListState ||
            node.isForDrawerClose != isForDrawerClose
        node.scrollState = scrollState
        node.lazyListState = lazyListState
        node.isForDrawerClose = isForDrawerClose
        if (stateChanged) {
            node.resetGesture()
        }
    }

    override fun InspectorInfo.inspectableProperties() {
        name = "orbitHorizontalScrollDrawerArbitration"
        properties["isForDrawerClose"] = isForDrawerClose
    }
}

private class OrbitDrawerArbitrationNode(
    var scrollState: ScrollState?,
    var lazyListState: LazyListState?,
    var isForDrawerClose: Boolean,
) : Modifier.Node(), PointerInputModifierNode, CompositionLocalConsumerModifierNode {
    private var activeLockOwner: OrbitDrawerGestureLockState? = null
    private var activeLockToken: Int = 0
    private var trackingGesture: Boolean = false
    private var primaryPointerId: Long = -1L
    private var startX: Float = 0f
    private var startY: Float = 0f
    private var decision: OrbitDrawerPanLock = OrbitDrawerPanLock.UNDECIDED

    private fun hasHorizontalScrollRange(): Boolean {
        val s = scrollState
        if (s != null) {
            return s.maxValue in 1 until Int.MAX_VALUE
        }
        val l = lazyListState
        if (l != null) {
            return l.canScrollForward || l.canScrollBackward
        }
        return false
    }

    private fun edgeScrollOffsetPx(): Float {
        val s = scrollState
        if (s != null) {
            return if (isForDrawerClose) {
                (s.maxValue - s.value).coerceAtLeast(0).toFloat()
            } else {
                s.value.toFloat()
            }
        }
        val l = lazyListState
        if (l != null) {
            return if (isForDrawerClose) {
                if (l.canScrollForward) 100f else 0f
            } else {
                if (l.firstVisibleItemIndex > 0) 100f else l.firstVisibleItemScrollOffset.toFloat()
            }
        }
        return 0f
    }

    private fun acquireLock(lockState: OrbitDrawerGestureLockState) {
        if (activeLockOwner === lockState && activeLockToken > 0) return
        releaseActiveLock()
        activeLockOwner = lockState
        activeLockToken = lockState.acquireLock()
    }

    private fun releaseActiveLock() {
        val owner = activeLockOwner
        val token = activeLockToken
        activeLockOwner = null
        activeLockToken = 0
        if (owner != null && token > 0) {
            owner.releaseLock(token)
        }
    }

    fun resetGesture() {
        trackingGesture = false
        primaryPointerId = -1L
        decision = OrbitDrawerPanLock.UNDECIDED
        releaseActiveLock()
    }

    override fun onPointerEvent(
        pointerEvent: PointerEvent,
        pass: PointerEventPass,
        bounds: IntSize,
    ) {
        if (pass != PointerEventPass.Initial) return
        val lockState = currentValueOf(LocalOrbitDrawerGestureLock)
        if (lockState == null) {
            if (trackingGesture || activeLockToken > 0) {
                resetGesture()
            }
            return
        }

        val changes = pointerEvent.changes
        var firstPressed: PointerInputChange? = null
        var primaryChange: PointerInputChange? = null
        for (i in changes.indices) {
            val change = changes[i]
            if (change.pressed) {
                if (firstPressed == null) {
                    firstPressed = change
                }
                if (trackingGesture && change.id.value == primaryPointerId) {
                    primaryChange = change
                }
            }
        }

        if (firstPressed == null) {
            if (trackingGesture || activeLockToken > 0) {
                resetGesture()
            }
            return
        }

        if (!trackingGesture) {
            trackingGesture = true
            primaryPointerId = firstPressed.id.value
            startX = firstPressed.position.x
            startY = firstPressed.position.y
            if (
                hasHorizontalScrollRange() &&
                edgeScrollOffsetPx() > OrbitDrawerGestureArbitration.LEFT_EDGE_EPSILON_PX
            ) {
                decision = OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL
                acquireLock(lockState)
            } else {
                decision = OrbitDrawerPanLock.UNDECIDED
            }
            return
        }

        if (decision != OrbitDrawerPanLock.UNDECIDED) {
            if (decision == OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL) {
                acquireLock(lockState)
            }
            return
        }

        val active = primaryChange ?: firstPressed.also {
            primaryPointerId = it.id.value
            startX = it.position.x
            startY = it.position.y
        }
        val dx = active.position.x - startX
        val dy = active.position.y - startY
        val slopPx = (currentValueOf(LocalViewConfiguration).touchSlop * 0.5f).coerceAtLeast(1f)
        if (abs(dx) < slopPx && abs(dy) < slopPx) return

        val isRtl = currentValueOf(LocalLayoutDirection) == LayoutDirection.Rtl
        val currentHasRange = hasHorizontalScrollRange()
        val currentEdgeOffset = edgeScrollOffsetPx()
        decision = if (isForDrawerClose) {
            OrbitDrawerGestureArbitration.evaluateCloseStart(
                hasHorizontalScrollRange = currentHasRange,
                trailingScrollOffsetPx = currentEdgeOffset,
                dx = dx,
                dy = dy,
                isRtl = isRtl,
            )
        } else {
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = currentHasRange,
                leadingScrollOffsetPx = currentEdgeOffset,
                dx = dx,
                dy = dy,
                isRtl = isRtl,
            )
        }
        if (decision == OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL) {
            acquireLock(lockState)
        }
    }

    override fun onCancelPointerInput() {
        resetGesture()
    }

    override fun onDetach() {
        resetGesture()
    }
}

private val OrbitFloatingButtonRipple = ripple(bounded = true)

/**
 * Multi-stop canvas gradient fade veil beneath floating top-bar chrome (zero hit interception).
 */
@Composable
fun OrbitHeaderFeatherVeil(
    height: Dp = OrbitChromeTokens.TopBarTotalHeight + 14.dp,
    modifier: Modifier = Modifier,
) {
    val canvas = OrbitTheme.colors.canvas
    val veilBrush = remember(canvas) {
        Brush.verticalGradient(
            0.00f to canvas,
            0.42f to canvas.copy(alpha = 0.96f),
            0.68f to canvas.copy(alpha = 0.72f),
            0.86f to canvas.copy(alpha = 0.28f),
            1.00f to canvas.copy(alpha = 0.00f),
        )
    }
    Box(
        modifier = modifier
            .fillMaxWidth()
            .height(height)
            .background(veilBrush),
    )
}

/**
 * Floating circular top-bar icon button (`40.dp` opaque hairline surface centered inside
 * a full `48.dp` Material 3 touch target with bounded native circular ripple).
 */
@Composable
fun OrbitFloatingHeaderIconButton(
    onClick: () -> Unit,
    contentDescription: String,
    modifier: Modifier = Modifier,
    active: Boolean = false,
    badgeColor: Color? = null, // NEVER pass a badge dot on the ••• button for context occupancy!
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) {
    val colors = OrbitTheme.colors
    val interactionSource = remember { MutableInteractionSource() }
    val containerColor = when {
        active && colors.isDark -> colors.tonalContainerHigh
        active -> colors.tonalContainer
        else -> colors.elevated
    }
    val borderColor = if (active) colors.borderStrong else colors.borderDefault
    val contentColor = if (enabled) colors.fgPrimary else colors.fgMuted.copy(alpha = 0.55f)
    val shadowElevation = if (!enabled) 0.dp else if (colors.isDark) 1.dp else 2.dp

    Box(
        modifier = modifier
            .size(OrbitChromeTokens.ChromeButtonHitTarget)
            .semantics(mergeDescendants = true) {
                this.contentDescription = contentDescription
            }
            .clickable(
                interactionSource = interactionSource,
                indication = null,
                enabled = enabled,
                role = Role.Button,
                onClick = onClick,
            ),
        contentAlignment = Alignment.Center,
    ) {
        Box(
            modifier = Modifier.size(OrbitChromeTokens.ChromeButtonVisualSize),
            contentAlignment = Alignment.Center,
        ) {
            Surface(
                modifier = Modifier.fillMaxSize(),
                shape = CircleShape,
                color = containerColor,
                contentColor = contentColor,
                border = BorderStroke(0.75.dp, borderColor),
                shadowElevation = shadowElevation,
            ) {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .indication(interactionSource, OrbitFloatingButtonRipple),
                    contentAlignment = Alignment.Center,
                ) {
                    content()
                }
            }
            if (badgeColor != null) {
                Box(
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(top = 1.dp, end = 1.dp)
                        .size(8.dp)
                        .clip(CircleShape)
                        .background(badgeColor, CircleShape)
                        .border(1.5.dp, colors.canvas, CircleShape),
                )
            }
        }
    }
}

val LocalOrbitColors = staticCompositionLocalOf { GraphiteDarkOrbitColors }
val LocalOrbitTypography = staticCompositionLocalOf { OrbitTypography }

object OrbitTheme {
    val colors: OrbitColors
        @Composable get() = LocalOrbitColors.current

    val typography: OrbitTypographyScale
        @Composable get() = LocalOrbitTypography.current
}

private val OrbitMaterialTypography = Typography(
    headlineSmall = OrbitTypography.title,
    titleLarge = OrbitTypography.title,
    titleMedium = OrbitTypography.bodySemiBold,
    titleSmall = OrbitTypography.subheadSemiBold,
    bodyLarge = OrbitTypography.body,
    bodyMedium = OrbitTypography.subhead,
    bodySmall = OrbitTypography.meta,
    labelLarge = OrbitTypography.subheadMedium,
    labelMedium = OrbitTypography.metaMedium,
    labelSmall = OrbitTypography.meta,
)

/**
 * Complete 36-slot Material 3 dark color scheme on the OKLCH 258° cool-slate neutral axis
 * (zero translucent tonal containers, zero stock purple defaults, hoisted once).
 */
private val DarkOrbitM3ColorScheme: ColorScheme = darkColorScheme(
    primary = GraphiteDarkOrbitColors.primary,
    onPrimary = GraphiteDarkOrbitColors.onPrimary,
    primaryContainer = GraphiteDarkOrbitColors.tonalContainer,
    onPrimaryContainer = GraphiteDarkOrbitColors.fgPrimary,
    inversePrimary = OrbitPalette.DarkInversePrimary,
    secondary = GraphiteDarkOrbitColors.fgSecondary,
    onSecondary = GraphiteDarkOrbitColors.onPrimary,
    secondaryContainer = GraphiteDarkOrbitColors.tonalContainer,
    onSecondaryContainer = GraphiteDarkOrbitColors.fgPrimary,
    tertiary = OrbitPalette.DarkInkTertiaryAccent,
    onTertiary = GraphiteDarkOrbitColors.onPrimary,
    tertiaryContainer = GraphiteDarkOrbitColors.tonalContainerHigh,
    onTertiaryContainer = GraphiteDarkOrbitColors.fgPrimary,
    background = GraphiteDarkOrbitColors.canvas,
    onBackground = GraphiteDarkOrbitColors.fgPrimary,
    surface = GraphiteDarkOrbitColors.canvas,
    onSurface = GraphiteDarkOrbitColors.fgPrimary,
    surfaceVariant = GraphiteDarkOrbitColors.surfaceRecessed,
    onSurfaceVariant = GraphiteDarkOrbitColors.fgSecondary,
    surfaceTint = Color.Transparent,
    inverseSurface = OrbitPalette.DarkInverseSurface,
    inverseOnSurface = OrbitPalette.DarkInverseOnSurface,
    error = GraphiteDarkOrbitColors.dangerRemoved,
    onError = OrbitPalette.DarkOnDanger,
    errorContainer = GraphiteDarkOrbitColors.dangerBg,
    onErrorContainer = OrbitPalette.DarkOnDangerContainer,
    outline = GraphiteDarkOrbitColors.borderDefault,
    outlineVariant = GraphiteDarkOrbitColors.hairline,
    scrim = GraphiteDarkOrbitColors.scrim,
    surfaceDim = OrbitPalette.DarkSurfaceDim,
    surfaceBright = OrbitPalette.DarkSurfaceBright,
    surfaceContainerLowest = OrbitPalette.DarkSurfaceRecessed,
    surfaceContainerLow = OrbitPalette.DarkSurfaceBase,
    surfaceContainer = OrbitPalette.DarkSurfaceRaised,
    surfaceContainerHigh = OrbitPalette.DarkTonalContainer,
    surfaceContainerHighest = OrbitPalette.DarkTonalContainerHigh,
)

/**
 * Complete 36-slot Material 3 light color scheme on the OKLCH 258° cool-slate neutral axis
 * (monotonic Alabaster Paper tonal steps, opaque containers, zero stock purple defaults).
 */
private val LightOrbitM3ColorScheme: ColorScheme = lightColorScheme(
    primary = LightOrbitColors.primary,
    onPrimary = LightOrbitColors.onPrimary,
    primaryContainer = LightOrbitColors.tonalContainer,
    onPrimaryContainer = LightOrbitColors.fgPrimary,
    inversePrimary = OrbitPalette.LightInversePrimary,
    secondary = LightOrbitColors.fgSecondary,
    onSecondary = LightOrbitColors.onPrimary,
    secondaryContainer = LightOrbitColors.tonalContainer,
    onSecondaryContainer = LightOrbitColors.fgPrimary,
    tertiary = OrbitPalette.LightInkTertiaryAccent,
    onTertiary = LightOrbitColors.onPrimary,
    tertiaryContainer = LightOrbitColors.tonalContainerHigh,
    onTertiaryContainer = LightOrbitColors.fgPrimary,
    background = LightOrbitColors.canvas,
    onBackground = LightOrbitColors.fgPrimary,
    surface = LightOrbitColors.canvas,
    onSurface = LightOrbitColors.fgPrimary,
    surfaceVariant = LightOrbitColors.surfaceRecessed,
    onSurfaceVariant = LightOrbitColors.fgSecondary,
    surfaceTint = Color.Transparent,
    inverseSurface = OrbitPalette.LightInverseSurface,
    inverseOnSurface = OrbitPalette.LightInverseOnSurface,
    error = LightOrbitColors.dangerRemoved,
    onError = OrbitPalette.LightOnDanger,
    errorContainer = LightOrbitColors.dangerBg,
    onErrorContainer = OrbitPalette.LightOnDangerContainer,
    outline = LightOrbitColors.borderDefault,
    outlineVariant = LightOrbitColors.hairline,
    scrim = LightOrbitColors.scrim,
    surfaceDim = OrbitPalette.LightSurfaceDim,
    surfaceBright = OrbitPalette.LightSurfaceBright,
    surfaceContainerLowest = OrbitPalette.LightSurfaceContainerLowest,
    surfaceContainerLow = OrbitPalette.LightSurfaceContainerLow,
    surfaceContainer = OrbitPalette.LightSurfaceRecessed,
    surfaceContainerHigh = OrbitPalette.LightTonalContainer,
    surfaceContainerHighest = OrbitPalette.LightTonalContainerHigh,
)

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> {
        val base = baseContext
        if (base == null || base === this) null else base.findActivity()
    }
    else -> null
}

@Composable
fun OrbitTheme(
    appearanceMode: OrbitAppearanceMode,
    content: @Composable () -> Unit,
) {
    val systemDark = isSystemInDarkTheme()
    val palette = when (appearanceMode) {
        OrbitAppearanceMode.LIGHT -> LightOrbitColors
        OrbitAppearanceMode.DARK -> GraphiteDarkOrbitColors
        OrbitAppearanceMode.SYSTEM -> if (systemDark) GraphiteDarkOrbitColors else LightOrbitColors
    }

    val view = LocalView.current
    if (!view.isInEditMode) {
        DisposableEffect(view, palette.isDark) {
            val activity = view.context.findActivity()
            if (activity != null) {
                val controller = WindowCompat.getInsetsController(activity.window, view)
                controller.isAppearanceLightStatusBars = !palette.isDark
                controller.isAppearanceLightNavigationBars = !palette.isDark
            }
            onDispose { }
        }
    }

    val motionEnv = rememberOrbitMotionEnvironment()
    val m3Scheme = if (palette.isDark) DarkOrbitM3ColorScheme else LightOrbitM3ColorScheme

    CompositionLocalProvider(
        LocalOrbitColors provides palette,
        LocalOrbitTypography provides OrbitTypography,
        LocalOrbitReducedMotion provides motionEnv.reducedMotion,
        LocalOrbitAppInForeground provides motionEnv.appInForeground,
    ) {
        MaterialTheme(
            colorScheme = m3Scheme,
            typography = OrbitMaterialTypography,
            content = content,
        )
    }
}

/**
 * Minimalist two-square geometric Copy icon matching Desktop Lucide `Copy` & iOS `square.on.square`.
 */
val OrbitCopyIcon: ImageVector by lazy {
    ImageVector.Builder(
        name = "OrbitCopy",
        defaultWidth = 24.dp,
        defaultHeight = 24.dp,
        viewportWidth = 24f,
        viewportHeight = 24f,
    ).apply {
        path(
            fill = null,
            stroke = SolidColor(Color.Black),
            strokeLineWidth = 1.9f,
            strokeLineCap = StrokeCap.Round,
            strokeLineJoin = StrokeJoin.Round,
        ) {
            moveTo(10f, 8f)
            lineTo(20f, 8f)
            reflectiveCurveToRelative(2f, 0f, 2f, 2f)
            lineTo(22f, 20f)
            reflectiveCurveToRelative(0f, 2f, -2f, 2f)
            lineTo(10f, 22f)
            reflectiveCurveToRelative(-2f, 0f, -2f, -2f)
            lineTo(8f, 10f)
            reflectiveCurveToRelative(0f, -2f, 2f, -2f)
            close()
        }
        path(
            fill = null,
            stroke = SolidColor(Color.Black),
            strokeLineWidth = 1.9f,
            strokeLineCap = StrokeCap.Round,
            strokeLineJoin = StrokeJoin.Round,
        ) {
            moveTo(4f, 16f)
            curveToRelative(-1.1f, 0f, -2f, -0.9f, -2f, -2f)
            verticalLineTo(4f)
            curveToRelative(0f, -1.1f, 0.9f, -2f, 2f, -2f)
            horizontalLineTo(14f)
            curveToRelative(1.1f, 0f, 2f, 0.9f, 2f, 2f)
        }
    }.build()
}

private val OrbitLockfileNames = setOf(
    "cargo.lock", "package-lock.json", "pnpm-lock.yaml", "yarn.lock",
    "bun.lock", "bun.lockb", "flake.lock", "poetry.lock", "uv.lock",
)

private val OrbitCodeExtensions = setOf(
    "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "swift",
    "kt", "kts", "java", "c", "h", "cc", "cpp", "hpp", "cs", "rb",
    "php", "lua", "zig", "nix", "proto", "graphql", "gql", "css",
    "scss", "less", "html", "vue", "svelte", "astro",
)

private object OrbitProviderBrandPalette {
    val ViewportSize = Size(24f, 24f)
    val Center = Offset(12f, 12f)
    val InnerDotColor = Color(0xE0FFFFFF)

    val CodexBrush: Brush = Brush.verticalGradient(
        0.0f to Color(0xFF9E94FF),
        0.5f to Color(0xFF6B8CFF),
        1.0f to Color(0xFF3B43FF),
        startY = 0f,
        endY = 24f,
    )
    val ClaudeColor = Color(0xFFD97757)
    val AntigravityBaseColor = Color(0xFF3186FF)
    val AntigravityGreenBrush: Brush = Brush.radialGradient(
        0.0f to Color(0xFF00B95C),
        0.58f to Color(0xD100B95C),
        1.0f to Color(0x0000B95C),
        center = Offset(2f, 11f),
        radius = 14f,
    )
    val AntigravityRedBrush: Brush = Brush.radialGradient(
        0.0f to Color(0xFFFC413D),
        0.55f to Color(0xC7FC413D),
        1.0f to Color(0x00FC413D),
        center = Offset(20f, 6f),
        radius = 13f,
    )
    val AntigravityYellowBrush: Brush = Brush.radialGradient(
        0.0f to Color(0xFFFFE432),
        0.55f to Color(0xE6FBBC04),
        1.0f to Color(0x00FBBC04),
        center = Offset(10.5f, 2f),
        radius = 10.5f,
    )

    private val GeminiColor = Color(0xFF4285F4)
    private val CursorColor = Color(0xFF10B981)
    private val CopilotColor = Color(0xFF6366F1)
    private val OpenCodeColor = Color(0xFF0EA5E9)
    private val GooseColor = Color(0xFFF59E0B)
    private val PiColor = Color(0xFFEC4899)
    private val KimiColor = Color(0xFF14B8A6)
    private val ClineColor = Color(0xFF8B5CF6)
    private val MistralVibeColor = Color(0xFFF97316)
    private val AugmentColor = Color(0xFF3B82F6)
    private val DshColor = Color(0xFF4D6BFE)
    private val DefaultColor = Color(0xFF64748B)

    fun fallbackColor(provider: FfiProviderKind): Color = when (provider) {
        FfiProviderKind.GEMINI_CLI -> GeminiColor
        FfiProviderKind.CURSOR_AGENT -> CursorColor
        FfiProviderKind.COPILOT -> CopilotColor
        FfiProviderKind.OPEN_CODE -> OpenCodeColor
        FfiProviderKind.GOOSE -> GooseColor
        FfiProviderKind.PI -> PiColor
        FfiProviderKind.KIMI -> KimiColor
        FfiProviderKind.CLINE -> ClineColor
        FfiProviderKind.MISTRAL_VIBE -> MistralVibeColor
        FfiProviderKind.AUGMENT -> AugmentColor
        FfiProviderKind.DSH -> DshColor
        FfiProviderKind.ACP -> DefaultColor
        else -> DefaultColor
    }
}

private val CodexComposePath: Path by lazy {
    PathParser().parsePathString(
        "M8.086.457a6.105 6.105 0 0 1 3.046-.415c1.333.153 2.521.72 3.564 1.7a.117.117 0 0 0 .107.029c1.408-.346 2.762-.224 4.061.366l.063.03.154.076c1.357.703 2.33 1.77 2.918 3.198.278.679.418 1.388.421 2.126a5.655 5.655 0 0 1-.18 1.631.167.167 0 0 0 .04.155 5.982 5.982 0 0 1 1.578 2.891c.385 1.901-.01 3.615-1.183 5.14l-.182.22a6.063 6.063 0 0 1-2.934 1.851.162.162 0 0 0-.108.102c-.255.736-.511 1.364-.987 1.992-1.199 1.582-2.962 2.462-4.948 2.451-1.583-.008-2.986-.587-4.21-1.736a.145.145 0 0 0-.14-.032c-.518.167-1.04.191-1.604.185a5.924 5.924 0 0 1-2.595-.622 6.058 6.058 0 0 1-2.146-1.781c-.203-.269-.404-.522-.551-.821a7.74 7.74 0 0 1-.495-1.283 6.11 6.11 0 0 1-.017-3.064.166.166 0 0 0 .008-.074.115.115 0 0 0-.037-.064 5.958 5.958 0 0 1-1.38-2.202 5.196 5.196 0 0 1-.333-1.589 6.915 6.915 0 0 1 .188-2.132c.45-1.484 1.309-2.648 2.577-3.493.282-.188.55-.334.802-.438.286-.12.573-.22.861-.304a.129.129 0 0 0 .087-.087A6.016 6.016 0 0 1 5.635 2.31C6.315 1.464 7.132.846 8.086.457zm-.804 7.85a.848.848 0 0 0-1.473.842l1.694 2.965-1.688 2.848a.849.849 0 0 0 1.46.864l1.94-3.272a.849.849 0 0 0 .007-.854l-1.94-3.393zm5.446 6.24a.849.849 0 0 0 0 1.695h4.848a.849.849 0 0 0 0-1.696h-4.848z"
    ).toPath().apply { fillType = PathFillType.EvenOdd }
}

private val ClaudeComposePath: Path by lazy {
    PathParser().parsePathString(
        "M4.709 15.955l4.72-2.647.08-.23-.08-.128H9.2l-.79-.048-2.698-.073-2.339-.097-2.266-.122-.571-.121L0 11.784l.055-.352.48-.321.686.06 1.52.103 2.278.158 1.652.097 2.449.255h.389l.055-.157-.134-.098-.103-.097-2.358-1.596-2.552-1.688-1.336-.972-.724-.491-.364-.462-.158-1.008.656-.722.881.06.225.061.893.686 1.908 1.476 2.491 1.833.365.304.145-.103.019-.073-.164-.274-1.355-2.446-1.446-2.49-.644-1.032-.17-.619a2.97 2.97 0 0 1-.104-.729L6.283.134 6.696 0l.996.134.42.364.62 1.414 1.002 2.229 1.555 3.03.456.898.243.832.091.255h.158V9.01l.128-1.706.237-2.095.23-2.695.08-.76.376-.91.747-.492.584.28.48.685-.067.444-.286 1.851-.559 2.903-.364 1.942h.212l.243-.242.985-1.306 1.652-2.064.73-.82.85-.904.547-.431h1.033l.76 1.129-.34 1.166-1.064 1.347-.881 1.142-1.264 1.7-.79 1.36.073.11.188-.02 2.856-.606 1.543-.28 1.841-.315.833.388.091.395-.328.807-1.969.486-2.309.462-3.439.813-.042.03.049.061 1.549.146.662.036h1.622l3.02.225.79.522.474.638-.079.485-1.215.62-1.64-.389-3.829-.91-1.312-.329h-.182v.11l1.093 1.068 2.006 1.81 2.509 2.33.127.578-.322.455-.34-.049-2.205-1.657-.851-.747-1.926-1.62h-.128v.17l.444.649 2.345 3.521.122 1.08-.17.353-.608.213-.668-.122-1.374-1.925-1.415-2.167-1.143-1.943-.14.08-.674 7.254-.316.37-.729.28-.607-.461-.322-.747.322-1.476.389-1.924.315-1.53.286-1.9.17-.632-.012-.042-.14.018-1.434 1.967-2.18 2.945-1.726 1.845-.414.164-.717-.37.067-.662.401-.589 2.388-3.036 1.44-1.882.93-1.086-.006-.158h-.055L4.132 18.56l-1.13.146-.487-.456.061-.746.231-.243 1.908-1.312-.006.006z"
    ).toPath()
}

private val AntigravityComposePath: Path by lazy {
    PathParser().parsePathString(
        "M21.751 22.607c1.34 1.005 3.35.335 1.508-1.508C17.73 15.74 18.904 1 12.037 1 5.17 1 6.342 15.74.815 21.1c-2.01 2.009.167 2.511 1.507 1.506 5.192-3.517 4.857-9.714 9.715-9.714 4.857 0 4.522 6.197 9.714 9.715z"
    ).toPath()
}

/**
 * Vector provider brand mark aligned 1:1 with Orbit Desktop (`provider-icons.tsx`) and iOS.
 * All paths, brushes, colors, and virtual viewport coordinates are hoisted for zero draw-pass allocation.
 */
@Composable
fun OrbitProviderIcon(
    provider: FfiProviderKind,
    size: Dp = 16.dp,
    modifier: Modifier = Modifier,
) {
    Canvas(modifier = modifier.size(size)) {
        val scale = this.size.minDimension / 24f
        val dx = (this.size.width - 24f * scale) * 0.5f
        val dy = (this.size.height - 24f * scale) * 0.5f

        withTransform({
            translate(dx, dy)
            scale(scale, scale, pivot = Offset.Zero)
        }) {
            when (provider) {
                FfiProviderKind.CODEX -> {
                    drawPath(
                        path = CodexComposePath,
                        brush = OrbitProviderBrandPalette.CodexBrush,
                    )
                }
                FfiProviderKind.CLAUDE_CODE -> {
                    drawPath(
                        path = ClaudeComposePath,
                        color = OrbitProviderBrandPalette.ClaudeColor,
                    )
                }
                FfiProviderKind.ANTIGRAVITY -> {
                    clipPath(AntigravityComposePath) {
                        val rectSize = OrbitProviderBrandPalette.ViewportSize
                        drawRect(color = OrbitProviderBrandPalette.AntigravityBaseColor, size = rectSize)
                        drawRect(brush = OrbitProviderBrandPalette.AntigravityGreenBrush, size = rectSize)
                        drawRect(brush = OrbitProviderBrandPalette.AntigravityRedBrush, size = rectSize)
                        drawRect(brush = OrbitProviderBrandPalette.AntigravityYellowBrush, size = rectSize)
                    }
                }
                else -> {
                    drawCircle(
                        color = OrbitProviderBrandPalette.fallbackColor(provider),
                        radius = 10f,
                        center = OrbitProviderBrandPalette.Center,
                    )
                    drawCircle(
                        color = OrbitProviderBrandPalette.InnerDotColor,
                        radius = 3.5f,
                        center = OrbitProviderBrandPalette.Center,
                    )
                }
            }
        }
    }
}

/**
 * 4-tier semantic haptics aligned with HarmonyOS & iOS (`H-36`).
 */
enum class OrbitHapticTier {
    SELECTION,
    ACTION,
    SUCCESS,
    WARNING,
}

class OrbitHapticPerformer(
    private val view: View,
    private val composeHaptics: HapticFeedback,
) {
    fun perform(tier: OrbitHapticTier) {
        val performed = when (tier) {
            OrbitHapticTier.SELECTION ->
                view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
            OrbitHapticTier.ACTION ->
                view.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
            OrbitHapticTier.SUCCESS ->
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    view.performHapticFeedback(HapticFeedbackConstants.CONFIRM)
                } else {
                    view.performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK)
                }
            OrbitHapticTier.WARNING ->
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    view.performHapticFeedback(HapticFeedbackConstants.REJECT)
                } else {
                    view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
                }
        }
        if (!performed) {
            val fallback = when (tier) {
                OrbitHapticTier.WARNING -> HapticFeedbackType.LongPress
                else -> HapticFeedbackType.TextHandleMove
            }
            composeHaptics.performHapticFeedback(fallback)
        }
    }
}

@Composable
fun rememberOrbitHaptics(): OrbitHapticPerformer {
    val view = LocalView.current
    val composeHaptics = LocalHapticFeedback.current
    return remember(view, composeHaptics) {
        OrbitHapticPerformer(view = view, composeHaptics = composeHaptics)
    }
}

/**
 * Canonical grouped inset card designed to sit on `OrbitTheme.colors.groupedCanvas` (`H-59`).
 * Light: `#FFFFFF` card with subtle hairline over `#F1F3F6` grouped canvas.
 * Dark:  `#20222B` card with subtle hairline over `#111217` grouped canvas.
 */
@Composable
fun OrbitGroupedInsetCard(
    modifier: Modifier = Modifier,
    cornerRadius: Dp = 14.dp,
    contentPadding: PaddingValues = PaddingValues(0.dp),
    content: @Composable ColumnScope.() -> Unit,
) {
    val colors = OrbitTheme.colors
    val shape = RoundedCornerShape(cornerRadius)
    Column(
        modifier = modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.elevated, shape)
            .border(OrbitSpacing.hairline, colors.hairline, shape)
            .padding(contentPadding),
        content = content,
    )
}

@Composable
fun OrbitGroupedSectionHeader(
    title: String,
    modifier: Modifier = Modifier,
    trailing: (@Composable () -> Unit)? = null,
) {
    val colors = OrbitTheme.colors
    val typography = OrbitTheme.typography
    Row(
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = OrbitSpacing.xs, vertical = OrbitSpacing.xs),
        horizontalArrangement = Arrangement.spacedBy(OrbitSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = title,
            style = typography.metaMedium,
            color = colors.fgMuted,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        if (trailing != null) {
            trailing()
        }
    }
}

/**
 * Lucide vector semantic file icon aligned 1:1 with Desktop & HarmonyOS (`H-60`).
 */
@DrawableRes
fun orbitSemanticFileLucideIcon(basename: String): Int {
    val lower = basename.lowercase()
    if (lower in OrbitLockfileNames || lower.endsWith(".lock")) {
        return OrbitLucideIcons.FileLock2
    }
    if (lower == "dockerfile" || lower.startsWith("dockerfile.") ||
        lower.startsWith(".env") || ".config." in lower
    ) {
        return OrbitLucideIcons.FileCog
    }
    if (lower == "makefile" || lower == "justfile") {
        return OrbitLucideIcons.FileTerminal
    }
    if (lower == "license" || lower.startsWith("readme") || lower.startsWith("changelog")) {
        return OrbitLucideIcons.FileText
    }
    return when (lower.substringAfterLast('.', "")) {
        "json", "jsonc", "jsonl" -> OrbitLucideIcons.FileJson2
        "toml", "yaml", "yml", "ini", "conf", "plist" -> OrbitLucideIcons.FileCog
        "sh", "zsh", "bash", "fish", "ps1" -> OrbitLucideIcons.FileTerminal
        "md", "mdx", "txt", "rst", "adoc" -> OrbitLucideIcons.FileText
        "png", "jpg", "jpeg", "webp", "gif", "svg", "ico", "icns", "bmp", "heic" -> OrbitLucideIcons.FileImage
        "sql", "sqlite", "db", "prisma" -> OrbitLucideIcons.Database
        in OrbitCodeExtensions -> OrbitLucideIcons.FileCode2
        else -> OrbitLucideIcons.File
    }
}

fun parseHexColor(hex: String?, fallback: Color): Color {
    if (hex.isNullOrBlank()) return fallback
    val clean = hex.trim().removePrefix("#")
    if (clean.length != 6 && clean.length != 8) return fallback
    return runCatching {
        val parsed = clean.toLong(16)
        if (clean.length == 6) {
            Color(parsed or 0xFF000000L)
        } else {
            Color(parsed)
        }
    }.getOrDefault(fallback)
}
