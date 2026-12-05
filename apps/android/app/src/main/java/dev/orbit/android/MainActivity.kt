package dev.orbit.android

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.captionBar
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dev.orbit.android.notifications.OrbitFirebaseMessagingBridge
import dev.orbit.android.notifications.OrbitNotificationHelper
import dev.orbit.android.store.HostRefreshPolicy
import dev.orbit.android.store.OrbitAndroidStore
import dev.orbit.android.ui.shell.OrbitAppShell
import dev.orbit.android.ui.theme.OrbitAppearanceMode
import dev.orbit.android.ui.theme.OrbitTheme
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map

class MainActivity : ComponentActivity() {
    private val store: OrbitAndroidStore by viewModels()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) {
            store.applyLaunchIntent(intent)
        }
        applyEdgeToEdgeBars(
            isDark = resolveIsDark(
                mode = store.state.value.appearanceMode,
                systemDark = isSystemNightMode(),
            ),
        )
        OrbitNotificationHelper.ensureChannels(this)
        OrbitFirebaseMessagingBridge.fetchCurrentTokenIfConfigured(this)

        val initialAppearanceMode = store.state.value.appearanceMode
        val initialHosts = store.state.value.hosts
        val initialOnlineHostIds = extractOnlineHostIds(initialHosts)
        setContent {
            val appearanceMode by remember(store) {
                store.state
                    .map { it.appearanceMode }
                    .distinctUntilChanged()
            }.collectAsStateWithLifecycle(initialValue = initialAppearanceMode)
            val systemDark = isSystemInDarkTheme()
            val isDark = resolveIsDark(mode = appearanceMode, systemDark = systemDark)

            DisposableEffect(isDark) {
                applyEdgeToEdgeBars(isDark)
                onDispose {}
            }

            val notifPermissionLauncher = rememberLauncherForActivityResult(
                contract = ActivityResultContracts.RequestPermission(),
            ) { _ -> Unit }

            val onlineHostIds by remember(store) {
                store.state
                    .map { it.hosts }
                    .distinctUntilChanged()
                    .map(::extractOnlineHostIds)
                    .distinctUntilChanged()
            }.collectAsStateWithLifecycle(initialValue = initialOnlineHostIds)

            LaunchedEffect(onlineHostIds) {
                if (onlineHostIds.isNotEmpty()) {
                    OrbitFirebaseMessagingBridge
                        .loadPersistedToken(this@MainActivity)
                        ?.let { store.registerPushToken(OrbitFirebaseMessagingBridge.PLATFORM_ANDROID_FCM, it) }
                }
            }

            val hasHosts by remember(store) {
                store.state
                    .map { it.hosts.isNotEmpty() }
                    .distinctUntilChanged()
            }.collectAsStateWithLifecycle(initialValue = initialHosts.isNotEmpty())

            LaunchedEffect(hasHosts) {
                if (hasHosts &&
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                    !OrbitNotificationHelper.hasNotificationPermission(this@MainActivity)
                ) {
                    val prefs = getSharedPreferences("orbit_android_prefs", Context.MODE_PRIVATE)
                    if (!prefs.getBoolean("requested_post_notifications_v1", false)) {
                        prefs.edit().putBoolean("requested_post_notifications_v1", true).apply()
                        notifPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                    }
                }
            }

            OrbitTheme(appearanceMode = appearanceMode) {
                Surface(
                    modifier = Modifier.fillMaxSize(),
                    color = OrbitTheme.colors.canvas,
                ) {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .windowInsetsPadding(
                                WindowInsets.displayCutout
                                    .union(WindowInsets.navigationBars)
                                    .only(WindowInsetsSides.Horizontal)
                                    .union(WindowInsets.captionBar.only(WindowInsetsSides.Top)),
                            ),
                    ) {
                        OrbitAppShellHost(store = store)
                    }
                }
            }
        }
    }

    override fun onStart() {
        super.onStart()
        store.onAppForeground()
    }

    override fun onStop() {
        if (!isChangingConfigurations) {
            store.onAppBackground()
        }
        super.onStop()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        store.applyLaunchIntent(intent)
    }

    private fun isSystemNightMode(): Boolean =
        (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES

    private fun applyEdgeToEdgeBars(isDark: Boolean) {
        val statusBarStyle = SystemBarStyle.auto(
            Color.TRANSPARENT,
            Color.TRANSPARENT,
        ) { _ -> isDark }
        val navigationBarStyle = if (isDark) {
            SystemBarStyle.dark(Color.TRANSPARENT)
        } else {
            SystemBarStyle.light(Color.TRANSPARENT, Color.TRANSPARENT)
        }
        enableEdgeToEdge(
            statusBarStyle = statusBarStyle,
            navigationBarStyle = navigationBarStyle,
        )
        window.isNavigationBarContrastEnforced = false
    }
}

private fun resolveIsDark(mode: OrbitAppearanceMode, systemDark: Boolean): Boolean =
    when (mode) {
        OrbitAppearanceMode.LIGHT -> false
        OrbitAppearanceMode.DARK -> true
        OrbitAppearanceMode.SYSTEM -> systemDark
    }

private fun extractOnlineHostIds(
    hosts: List<uniffi.orbit_ffi_uniffi.FfiHostCard>,
): Set<String> {
    if (hosts.isEmpty()) return emptySet()
    val out = LinkedHashSet<String>(hosts.size)
    for (host in hosts) {
        if (HostRefreshPolicy.isOnline(host.connectionState)) {
            out.add(host.hostId)
        }
    }
    return out
}

@Composable
private fun OrbitAppShellHost(store: OrbitAndroidStore) {
    val ui by store.state.collectAsStateWithLifecycle()
    OrbitAppShell(
        ui = ui,
        store = store,
    )
}
