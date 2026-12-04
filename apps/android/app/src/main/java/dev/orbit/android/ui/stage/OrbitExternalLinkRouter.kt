package dev.orbit.android.ui.stage

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.browser.customtabs.CustomTabColorSchemeParams
import androidx.browser.customtabs.CustomTabsClient
import androidx.browser.customtabs.CustomTabsIntent
import androidx.browser.customtabs.CustomTabsService
import androidx.compose.runtime.staticCompositionLocalOf
import java.net.URI

/**
 * External link launch policy for Orbit Android.
 *
 * Designed from first principles with zero vendor/domain hardcoding:
 * - [SMART]: probe OS-registered native apps first (`FLAG_ACTIVITY_REQUIRE_NON_BROWSER` on API 30+)
 *   for public web URLs; otherwise open in a themed in-app Custom Tab that preserves login cookies,
 *   Passkeys/Autofill, enterprise SSO, and does not dismiss open Orbit modal sheets.
 * - [EXTERNAL_BROWSER]: skip the native-app probe and delegate straight to the OS default browser.
 */
enum class OrbitExternalLinkMode {
    SMART,
    EXTERNAL_BROWSER,
}

enum class ExternalLinkClassification {
    PUBLIC_WEB,
    LOCAL_OR_PRIVATE_WEB,
    NON_WEB_SCHEME,
    UNSUPPORTED,
}

enum class ExternalLinkLaunchStep {
    NATIVE_APP_ONLY,
    CUSTOM_TABS,
    SYSTEM_ACTION_VIEW,
}

typealias OrbitExternalLinkOpener = (url: String, mode: OrbitExternalLinkMode) -> Boolean

val LocalExternalLinkOpener = staticCompositionLocalOf<OrbitExternalLinkOpener?> { null }

private val SCHEME_REGEX = Regex("""^([a-zA-Z][a-zA-Z0-9+.-]*):""")
private val DANGEROUS_SCHEMES = setOf(
    "javascript",
    "data",
    "vbscript",
    "blob",
    "file",
    "about",
    "intent",
    "content",
    "android.resource",
    "android-app",
)
private val INTERNAL_OR_EDITOR_SCHEMES = setOf("vscode", "vscode-insiders", "cursor", "zed")
private val OPAQUE_SAFE_NON_WEB_SCHEMES = setOf("mailto", "tel", "sms", "smsto", "facetime", "facetime-audio", "geo")

internal fun isSafeNonWebSchemeLink(rawUrl: String): Boolean {
    val trimmed = rawUrl.trim()
    if (trimmed.isEmpty()) return false
    val scheme = SCHEME_REGEX.find(trimmed)?.groupValues?.getOrNull(1)?.lowercase() ?: return false
    if (scheme.length <= 1) return false // Reject Windows drive letters (`C:\...`)
    if (scheme == "http" || scheme == "https" || scheme in DANGEROUS_SCHEMES || scheme in INTERNAL_OR_EDITOR_SCHEMES) {
        return false
    }
    val afterColon = trimmed.substring(scheme.length + 1)
    if (afterColon.trim().isEmpty()) return false
    if (afterColon.startsWith("//")) return afterColon.length > 2
    return scheme in OPAQUE_SAFE_NON_WEB_SCHEMES
}

/**
 * Pure, JVM-testable URL classifier used to decide whether a link is eligible for OS native-app
 * probing vs. direct in-app Custom Tabs / safe non-web OS dispatch (`mailto:`, `tel:`, `sms:`, etc.).
 */
fun classifyExternalLink(rawUrl: String): ExternalLinkClassification {
    val trimmed = rawUrl.trim()
    if (trimmed.isEmpty()) return ExternalLinkClassification.UNSUPPORTED

    val scheme = SCHEME_REGEX.find(trimmed)?.groupValues?.getOrNull(1)?.lowercase()
        ?: return ExternalLinkClassification.UNSUPPORTED
    if (scheme.length <= 1 || scheme in DANGEROUS_SCHEMES || scheme in INTERNAL_OR_EDITOR_SCHEMES) {
        return ExternalLinkClassification.UNSUPPORTED
    }

    return when (scheme) {
        "http", "https" -> {
            val host = extractNormalizedHost(trimmed)
                ?: return ExternalLinkClassification.UNSUPPORTED
            if (isLoopbackOrPrivateHost(host)) {
                ExternalLinkClassification.LOCAL_OR_PRIVATE_WEB
            } else {
                ExternalLinkClassification.PUBLIC_WEB
            }
        }
        else -> {
            if (isSafeNonWebSchemeLink(trimmed)) {
                ExternalLinkClassification.NON_WEB_SCHEME
            } else {
                ExternalLinkClassification.UNSUPPORTED
            }
        }
    }
}

internal fun extractNormalizedHost(rawUrl: String): String? {
    val parsedHost = runCatching { URI(rawUrl).host }.getOrNull()?.takeIf { it.isNotBlank() }
    val host = parsedHost ?: extractHostFallback(rawUrl) ?: return null
    val cleaned = host.trim()
        .removePrefix("[")
        .removeSuffix("]")
        .trimEnd('.')
        .lowercase()
    return cleaned.takeIf { it.isNotEmpty() }
}

private fun extractHostFallback(rawUrl: String): String? {
    val authorityStart = rawUrl.indexOf("://")
    if (authorityStart < 0) return null
    val afterScheme = rawUrl.substring(authorityStart + 3)
    val endIdx = afterScheme.indexOfAny(charArrayOf('/', '?', '#'))
    val authority = if (endIdx >= 0) afterScheme.substring(0, endIdx) else afterScheme
    val hostPort = authority.substringAfterLast('@')
    if (hostPort.isEmpty()) return null
    if (hostPort.startsWith("[")) {
        val closeBracket = hostPort.indexOf(']')
        return if (closeBracket > 1) hostPort.substring(1, closeBracket) else null
    }
    return hostPort.substringBefore(':').takeIf { it.isNotBlank() }
}

internal fun isLoopbackOrPrivateHost(normalizedHost: String): Boolean {
    if (normalizedHost == "localhost" ||
        normalizedHost.endsWith(".localhost") ||
        normalizedHost.endsWith(".local") ||
        normalizedHost.endsWith(".internal") ||
        normalizedHost.endsWith(".lan") ||
        normalizedHost.endsWith(".home.arpa") ||
        normalizedHost.endsWith(".ts.net") ||
        normalizedHost == "::1" ||
        normalizedHost == "::" ||
        normalizedHost == "0:0:0:0:0:0:0:1"
    ) {
        return true
    }

    if ('.' !in normalizedHost && ':' !in normalizedHost) {
        // Single-label intranet hostname (e.g. `devbox`, `gitlab`, `jira`)
        return normalizedHost.isNotEmpty()
    }

    parseIpv4Octets(normalizedHost)?.let { octets ->
        val b0 = octets[0]
        val b1 = octets[1]
        return b0 == 127 || // loopback 127.0.0.0/8
            b0 == 10 || // RFC 1918 10.0.0.0/8
            b0 == 0 || // 0.0.0.0/8
            (b0 == 172 && b1 in 16..31) || // RFC 1918 172.16.0.0/12
            (b0 == 192 && b1 == 168) || // RFC 1918 192.168.0.0/16
            (b0 == 169 && b1 == 254) || // link-local 169.254.0.0/16
            (b0 == 100 && b1 in 64..127) // CGNAT / Tailscale 100.64.0.0/10
    }

    if (':' in normalizedHost) {
        val firstHextet = normalizedHost.substringBefore(':')
        if (firstHextet.startsWith("fc") || firstHextet.startsWith("fd")) return true
        if (firstHextet.startsWith("fe8") ||
            firstHextet.startsWith("fe9") ||
            firstHextet.startsWith("fea") ||
            firstHextet.startsWith("feb")
        ) {
            return true
        }
    }

    return false
}

private fun parseIpv4Octets(host: String): IntArray? {
    val parts = host.split('.')
    if (parts.size != 4) return null
    val octets = IntArray(4)
    for (i in 0 until 4) {
        val part = parts[i]
        if (part.isEmpty() || part.length > 3 || !part.all { it.isDigit() }) return null
        val value = part.toIntOrNull() ?: return null
        if (value !in 0..255) return null
        octets[i] = value
    }
    return octets
}

/**
 * Pure launch-step planner for deterministic unit tests across Android API levels, URL types,
 * Custom Tabs availability, and explicit browser overrides.
 */
fun resolveExternalLinkLaunchOrder(
    apiLevel: Int,
    classification: ExternalLinkClassification,
    hasCustomTabsProvider: Boolean,
    mode: OrbitExternalLinkMode = OrbitExternalLinkMode.SMART,
): List<ExternalLinkLaunchStep> {
    if (classification == ExternalLinkClassification.UNSUPPORTED) return emptyList()
    if (classification == ExternalLinkClassification.NON_WEB_SCHEME) {
        return listOf(ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW)
    }
    if (mode == OrbitExternalLinkMode.EXTERNAL_BROWSER) {
        return listOf(ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW)
    }
    return buildList {
        if (classification == ExternalLinkClassification.PUBLIC_WEB && apiLevel >= Build.VERSION_CODES.R) {
            add(ExternalLinkLaunchStep.NATIVE_APP_ONLY)
        }
        if (hasCustomTabsProvider) {
            add(ExternalLinkLaunchStep.CUSTOM_TABS)
        }
        add(ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW)
    }
}

internal fun resolveCustomTabsPackage(context: Context): String? {
    val defaultSupporting = runCatching { CustomTabsClient.getPackageName(context, null) }.getOrNull()
    if (!defaultSupporting.isNullOrBlank()) return defaultSupporting

    val pm = context.packageManager
    val serviceIntent = Intent(CustomTabsService.ACTION_CUSTOM_TABS_CONNECTION)
    val services = runCatching {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.queryIntentServices(serviceIntent, PackageManager.ResolveInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            pm.queryIntentServices(serviceIntent, 0)
        }
    }.getOrDefault(emptyList())

    val candidatePackages = services.mapNotNull { it.serviceInfo?.packageName }.distinct()
    if (candidatePackages.isEmpty()) return null
    return runCatching { CustomTabsClient.getPackageName(context, candidatePackages, false) }.getOrNull()
        ?: candidatePackages.firstOrNull()
}

/**
 * Universal first-principles external link launcher for Orbit Android.
 *
 * Returns `true` if the URL was handed off to an installed native app, Custom Tabs, or the system
 * browser; returns `false` if the URL scheme is disallowed or no handler could open it.
 */
fun openExternalLink(
    context: Context,
    rawUrl: String,
    isDark: Boolean,
    toolbarColorArgb: Int,
    mode: OrbitExternalLinkMode = OrbitExternalLinkMode.SMART,
): Boolean {
    val trimmed = rawUrl.trim()
    val classification = classifyExternalLink(trimmed)
    if (classification == ExternalLinkClassification.UNSUPPORTED) return false

    val parsedUri = runCatching { Uri.parse(trimmed) }.getOrNull() ?: return false
    val customTabsPkg = if (
        mode == OrbitExternalLinkMode.SMART &&
        classification != ExternalLinkClassification.NON_WEB_SCHEME
    ) {
        resolveCustomTabsPackage(context)
    } else {
        null
    }

    val steps = resolveExternalLinkLaunchOrder(
        apiLevel = Build.VERSION.SDK_INT,
        classification = classification,
        hasCustomTabsProvider = !customTabsPkg.isNullOrBlank(),
        mode = mode,
    )

    for (step in steps) {
        val launched = when (step) {
            ExternalLinkLaunchStep.NATIVE_APP_ONLY -> launchNativeAppOnly(context, parsedUri)
            ExternalLinkLaunchStep.CUSTOM_TABS -> launchCustomTab(
                context = context,
                uri = parsedUri,
                customTabsPackage = customTabsPkg,
                isDark = isDark,
                toolbarColorArgb = toolbarColorArgb,
            )
            ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW -> launchSystemActionView(
                context = context,
                uri = parsedUri,
                isWeb = classification != ExternalLinkClassification.NON_WEB_SCHEME,
            )
        }
        if (launched) return true
    }

    return false
}

private fun launchNativeAppOnly(context: Context, uri: Uri): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return false
    val intent = Intent(Intent.ACTION_VIEW, uri).apply {
        addCategory(Intent.CATEGORY_BROWSABLE)
        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REQUIRE_NON_BROWSER)
    }
    return try {
        context.startActivity(intent)
        true
    } catch (_: ActivityNotFoundException) {
        false
    } catch (_: SecurityException) {
        false
    } catch (_: Throwable) {
        false
    }
}

private fun launchCustomTab(
    context: Context,
    uri: Uri,
    customTabsPackage: String?,
    isDark: Boolean,
    toolbarColorArgb: Int,
): Boolean {
    if (customTabsPackage.isNullOrBlank()) return false
    return try {
        val schemeParams = CustomTabColorSchemeParams.Builder()
            .setToolbarColor(toolbarColorArgb)
            .setNavigationBarColor(toolbarColorArgb)
            .build()
        val customTabsIntent = CustomTabsIntent.Builder()
            .setColorScheme(
                if (isDark) CustomTabsIntent.COLOR_SCHEME_DARK else CustomTabsIntent.COLOR_SCHEME_LIGHT,
            )
            .setDefaultColorSchemeParams(schemeParams)
            .setShowTitle(true)
            .setUrlBarHidingEnabled(true)
            .setShareState(CustomTabsIntent.SHARE_STATE_ON)
            .build()
        customTabsIntent.intent.setPackage(customTabsPackage)
        customTabsIntent.intent.putExtra(
            Intent.EXTRA_REFERRER,
            Uri.parse("android-app://${context.packageName}"),
        )
        if (context !is Activity) {
            customTabsIntent.intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        customTabsIntent.launchUrl(context, uri)
        true
    } catch (_: Throwable) {
        false
    }
}

private fun launchSystemActionView(
    context: Context,
    uri: Uri,
    isWeb: Boolean,
): Boolean {
    val intent = Intent(Intent.ACTION_VIEW, uri).apply {
        if (isWeb) {
            addCategory(Intent.CATEGORY_BROWSABLE)
        }
        if (context !is Activity) {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
    }
    return try {
        context.startActivity(intent)
        true
    } catch (_: Throwable) {
        false
    }
}
