package dev.orbit.android.ui.theme

import android.content.Context
import android.database.ContentObserver
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.Easing
import androidx.compose.animation.core.TweenSpec
import androidx.compose.animation.core.tween
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalViewConfiguration
import androidx.compose.ui.platform.ViewConfiguration

/**
 * Canonical *Orbital Quiet Precision* motion tokens matching `.interface-design/system.md`
 * and `docs/design/README.md` (fast ease-out, compositor-only, reduced-motion compliant).
 */
object OrbitMotion {
    const val DUR_FAST = 110
    const val DUR_UI = 150
    const val DUR_OVERLAY = 190
    const val DUR_PANEL = 240
    const val DUR_EXIT = 130

    /** Unified 300ms long-press threshold across Sidebar, Composer, and Stage (H-32). */
    const val LONG_PRESS_DURATION_MS = 300L

    /** Snappy entrance & tactile press: cubic-bezier(0.23, 1, 0.32, 1). */
    val EaseOutExpo: Easing = CubicBezierEasing(0.23f, 1.0f, 0.32f, 1.0f)

    /** Subtle opacity fades & disclosures: cubic-bezier(0.25, 1, 0.5, 1). */
    val EaseOutQuart: Easing = CubicBezierEasing(0.25f, 1.0f, 0.5f, 1.0f)

    /** Structural pane slides & foldable transitions: cubic-bezier(0.32, 0.72, 0, 1). */
    val EasePanel: Easing = CubicBezierEasing(0.32f, 0.72f, 0.0f, 1.0f)

    fun resolveDurationMs(durationMs: Int, reducedMotion: Boolean): Int =
        if (reducedMotion) 0 else durationMs.coerceAtLeast(0)

    fun <T> fastSpec(reducedMotion: Boolean = false): TweenSpec<T> = tween(
        durationMillis = resolveDurationMs(DUR_FAST, reducedMotion),
        easing = EaseOutExpo,
    )

    fun <T> uiSpec(reducedMotion: Boolean = false): TweenSpec<T> = tween(
        durationMillis = resolveDurationMs(DUR_UI, reducedMotion),
        easing = EaseOutExpo,
    )

    fun <T> overlaySpec(reducedMotion: Boolean = false): TweenSpec<T> = tween(
        durationMillis = resolveDurationMs(DUR_OVERLAY, reducedMotion),
        easing = EaseOutExpo,
    )

    fun <T> panelSpec(reducedMotion: Boolean = false): TweenSpec<T> = tween(
        durationMillis = resolveDurationMs(DUR_PANEL, reducedMotion),
        easing = EasePanel,
    )

    fun <T> exitSpec(reducedMotion: Boolean = false): TweenSpec<T> = tween(
        durationMillis = resolveDurationMs(DUR_EXIT, reducedMotion),
        easing = EaseOutQuart,
    )
}

fun resolveDurationMs(durationMs: Int, reducedMotion: Boolean): Int =
    OrbitMotion.resolveDurationMs(durationMs, reducedMotion)

private fun readAnimatorReducedMotion(context: Context): Boolean =
    runCatching {
        val scale = Settings.Global.getFloat(
            context.contentResolver,
            Settings.Global.ANIMATOR_DURATION_SCALE,
            1.0f,
        )
        scale <= 0f
    }.getOrDefault(false)

/**
 * Observes Android's `Settings.Global.ANIMATOR_DURATION_SCALE <= 0f` live so animations
 * immediately honor OS reduced-motion preferences (`H-36`).
 */
@Composable
fun rememberReducedMotionEnabled(): Boolean {
    val context = LocalContext.current
    var reduced by remember(context) { mutableStateOf(readAnimatorReducedMotion(context)) }

    DisposableEffect(context) {
        val resolver = context.contentResolver
        val uri = Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE)
        val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) {
                reduced = readAnimatorReducedMotion(context)
            }
        }
        val registered = runCatching {
            if (uri != null) {
                resolver.registerContentObserver(uri, false, observer)
                true
            } else {
                false
            }
        }.getOrDefault(false)
        onDispose {
            if (registered) {
                runCatching { resolver.unregisterContentObserver(observer) }
            }
        }
    }

    return reduced
}

@Composable
fun rememberReducedMotion(): Boolean = rememberReducedMotionEnabled()

/**
 * Provides Orbit's unified 300ms long-press threshold (`H-32`) via `LocalViewConfiguration`
 * so `combinedClickable` responds snappily without conflicting with list scroll physics.
 */
@Composable
fun ProvideOrbitLongPressConfiguration(
    durationMs: Long = OrbitMotion.LONG_PRESS_DURATION_MS,
    content: @Composable () -> Unit,
) {
    val base = LocalViewConfiguration.current
    val custom = remember(base, durationMs) {
        object : ViewConfiguration by base {
            override val longPressTimeoutMillis: Long = durationMs
        }
    }
    CompositionLocalProvider(LocalViewConfiguration provides custom, content = content)
}
