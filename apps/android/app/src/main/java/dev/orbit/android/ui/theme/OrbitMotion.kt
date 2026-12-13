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
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalViewConfiguration
import androidx.compose.ui.platform.ViewConfiguration
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner

/**
 * Canonical *Orbital Quiet Precision* motion tokens matching `docs/design/desktop-design-system.md`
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

    private val ZeroSpecExpo: TweenSpec<Any> = tween(durationMillis = 0, easing = EaseOutExpo)
    private val ZeroSpecPanel: TweenSpec<Any> = tween(durationMillis = 0, easing = EasePanel)
    private val ZeroSpecQuart: TweenSpec<Any> = tween(durationMillis = 0, easing = EaseOutQuart)

    private val FastSpecCached: TweenSpec<Any> = tween(durationMillis = DUR_FAST, easing = EaseOutExpo)
    private val UiSpecCached: TweenSpec<Any> = tween(durationMillis = DUR_UI, easing = EaseOutExpo)
    private val OverlaySpecCached: TweenSpec<Any> = tween(durationMillis = DUR_OVERLAY, easing = EaseOutExpo)
    private val PanelSpecCached: TweenSpec<Any> = tween(durationMillis = DUR_PANEL, easing = EasePanel)
    private val ExitSpecCached: TweenSpec<Any> = tween(durationMillis = DUR_EXIT, easing = EaseOutQuart)

    fun resolveDurationMs(durationMs: Int, reducedMotion: Boolean): Int =
        if (reducedMotion) 0 else durationMs.coerceAtLeast(0)

    @Suppress("UNCHECKED_CAST")
    fun <T> fastSpec(reducedMotion: Boolean = false): TweenSpec<T> =
        (if (reducedMotion) ZeroSpecExpo else FastSpecCached) as TweenSpec<T>

    @Suppress("UNCHECKED_CAST")
    fun <T> uiSpec(reducedMotion: Boolean = false): TweenSpec<T> =
        (if (reducedMotion) ZeroSpecExpo else UiSpecCached) as TweenSpec<T>

    @Suppress("UNCHECKED_CAST")
    fun <T> overlaySpec(reducedMotion: Boolean = false): TweenSpec<T> =
        (if (reducedMotion) ZeroSpecExpo else OverlaySpecCached) as TweenSpec<T>

    @Suppress("UNCHECKED_CAST")
    fun <T> panelSpec(reducedMotion: Boolean = false): TweenSpec<T> =
        (if (reducedMotion) ZeroSpecPanel else PanelSpecCached) as TweenSpec<T>

    @Suppress("UNCHECKED_CAST")
    fun <T> exitSpec(reducedMotion: Boolean = false): TweenSpec<T> =
        (if (reducedMotion) ZeroSpecQuart else ExitSpecCached) as TweenSpec<T>

    @Composable
    @ReadOnlyComposable
    fun <T> fastSpecCurrent(): TweenSpec<T> = fastSpec(LocalOrbitReducedMotion.current)

    @Composable
    @ReadOnlyComposable
    fun <T> uiSpecCurrent(): TweenSpec<T> = uiSpec(LocalOrbitReducedMotion.current)

    @Composable
    @ReadOnlyComposable
    fun <T> overlaySpecCurrent(): TweenSpec<T> = overlaySpec(LocalOrbitReducedMotion.current)

    @Composable
    @ReadOnlyComposable
    fun <T> panelSpecCurrent(): TweenSpec<T> = panelSpec(LocalOrbitReducedMotion.current)

    @Composable
    @ReadOnlyComposable
    fun <T> exitSpecCurrent(): TweenSpec<T> = exitSpec(LocalOrbitReducedMotion.current)
}

/**
 * Root-provided reduced-motion flag backed by a single app-wide `ContentObserver`
 * inside `OrbitTheme` (`ANIMATOR_DURATION_SCALE <= 0f || TRANSITION_ANIMATION_SCALE <= 0f`).
 */
val LocalOrbitReducedMotion = staticCompositionLocalOf { false }

/**
 * Root-provided foreground visibility flag (`Lifecycle.State.STARTED`) so ambient
 * infinite animations pause when the window moves off-screen or into the background.
 */
val LocalOrbitAppInForeground = staticCompositionLocalOf { true }

@Immutable
internal data class OrbitMotionEnvironment(
    val reducedMotion: Boolean,
    val appInForeground: Boolean,
)

private val DefaultOrbitMotionEnvironment = OrbitMotionEnvironment(
    reducedMotion = false,
    appInForeground = true,
)

fun resolveDurationMs(durationMs: Int, reducedMotion: Boolean): Int =
    OrbitMotion.resolveDurationMs(durationMs, reducedMotion)

private fun readSystemReducedMotion(context: Context): Boolean =
    runCatching {
        val resolver = context.contentResolver
        val animatorScale = Settings.Global.getFloat(
            resolver,
            Settings.Global.ANIMATOR_DURATION_SCALE,
            1.0f,
        )
        val transitionScale = Settings.Global.getFloat(
            resolver,
            Settings.Global.TRANSITION_ANIMATION_SCALE,
            1.0f,
        )
        animatorScale <= 0f || transitionScale <= 0f
    }.getOrDefault(false)

/**
 * Registers a single app-wide `ContentObserver` and `LifecycleEventObserver` at the root
 * `OrbitTheme` so leaf composables (including scrolling `LazyColumn` rows) read reduced-motion
 * and foreground state in O(1) with zero per-row allocations or binder IPC.
 */
@Composable
internal fun rememberOrbitMotionEnvironment(): OrbitMotionEnvironment {
    val view = LocalView.current
    if (view.isInEditMode) {
        return DefaultOrbitMotionEnvironment
    }

    val context = LocalContext.current
    val appContext = remember(context) { context.applicationContext ?: context }
    val lifecycleOwner = LocalLifecycleOwner.current

    var reduced by remember(appContext) {
        mutableStateOf(readSystemReducedMotion(appContext))
    }
    var inForeground by remember(lifecycleOwner) {
        mutableStateOf(lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED))
    }

    DisposableEffect(appContext, lifecycleOwner) {
        val resolver = appContext.contentResolver
        val observer = object : ContentObserver(Handler(Looper.getMainLooper())) {
            override fun onChange(selfChange: Boolean) {
                reduced = readSystemReducedMotion(appContext)
            }
        }
        var registered = false
        val uris = listOfNotNull(
            Settings.Global.getUriFor(Settings.Global.ANIMATOR_DURATION_SCALE),
            Settings.Global.getUriFor(Settings.Global.TRANSITION_ANIMATION_SCALE),
        )
        for (uri in uris) {
            val ok = runCatching {
                resolver.registerContentObserver(uri, false, observer)
                true
            }.getOrDefault(false)
            if (ok) {
                registered = true
            }
        }

        val lifecycleObserver = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START -> {
                    inForeground = true
                    reduced = readSystemReducedMotion(appContext)
                }
                Lifecycle.Event.ON_STOP -> {
                    inForeground = false
                }
                else -> Unit
            }
        }
        lifecycleOwner.lifecycle.addObserver(lifecycleObserver)

        onDispose {
            lifecycleOwner.lifecycle.removeObserver(lifecycleObserver)
            if (registered) {
                runCatching { resolver.unregisterContentObserver(observer) }
            }
        }
    }

    return remember(reduced, inForeground) {
        OrbitMotionEnvironment(
            reducedMotion = reduced,
            appInForeground = inForeground,
        )
    }
}

/**
 * Returns the OS reduced-motion preference provided once by `OrbitTheme` via
 * [LocalOrbitReducedMotion] (O(1), zero per-call-site observer allocation or binder IPC).
 */
@Composable
@ReadOnlyComposable
fun rememberReducedMotionEnabled(): Boolean = LocalOrbitReducedMotion.current

/**
 * Unified alias of [rememberReducedMotionEnabled] backed by [LocalOrbitReducedMotion].
 */
@Composable
@ReadOnlyComposable
fun rememberReducedMotion(): Boolean = LocalOrbitReducedMotion.current

/**
 * Returns `true` only when ambient loops should actively run: item is visible on screen,
 * reduced motion is off, and the host window is in the foreground (`STARTED`).
 */
@Composable
@ReadOnlyComposable
fun rememberAmbientMotionActive(isVisible: Boolean = true): Boolean =
    isVisible && !LocalOrbitReducedMotion.current && LocalOrbitAppInForeground.current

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
