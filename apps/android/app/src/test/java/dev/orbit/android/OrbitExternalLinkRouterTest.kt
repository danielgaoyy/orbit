package dev.orbit.android

import androidx.compose.ui.platform.UriHandler
import dev.orbit.android.ui.stage.ExternalLinkClassification
import dev.orbit.android.ui.stage.ExternalLinkLaunchStep
import dev.orbit.android.ui.stage.OrbitExternalLinkMode
import dev.orbit.android.ui.stage.classifyExternalLink
import dev.orbit.android.ui.stage.openStageLink
import dev.orbit.android.ui.stage.resolveExternalLinkLaunchOrder
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OrbitExternalLinkRouterTest {

    @Test
    fun classifiesPublicWebIncludingEnterpriseCustomDomainsWithoutVendorHardcoding() {
        val publicUrls = listOf(
            "https://github.com/orbit/orbit/pull/151",
            "https://acme.feishu.cn/docx/abc123?from=chat#section-2",
            "https://docs.company-internal.example/wiki/onboarding",
            "https://alidocs.dingtalk.com/i/nodes/xyz",
            "https://172.15.0.1/status",
            "https://172.32.0.1/status",
            "https://100.128.0.1/status",
            "http://8.8.8.8:8080/health",
        )
        publicUrls.forEach { url ->
            assertEquals(
                "Expected PUBLIC_WEB for $url",
                ExternalLinkClassification.PUBLIC_WEB,
                classifyExternalLink(url),
            )
        }
    }

    @Test
    fun classifiesLoopbackPrivateLanAndMdnsUrlsAsLocalOrPrivateWeb() {
        val localUrls = listOf(
            "http://localhost:3000/dashboard",
            "https://api.localhost:8443/v1",
            "http://127.0.0.1:6868/",
            "http://127.42.0.1:8080/preview",
            "http://10.0.0.12:5173/",
            "http://172.16.0.1:3000",
            "http://172.31.255.254:8000",
            "http://192.168.1.50:4000",
            "http://169.254.169.254/latest",
            "http://100.64.0.10:3000",
            "http://0.0.0.0:8080",
            "http://[::1]:3000/app",
            "http://[fd00::1]:8080",
            "http://[fe80::1]:8080",
            "http://dev-macbook.local:5173/",
            "http://devbox/build",
            "https://git.internal/review",
            "http://nas.lan:8080/logs",
            "http://router.home.arpa/",
            "https://devbox.example.ts.net",
            "https://devbox.example.ts.net/dashboard",
        )
        localUrls.forEach { url ->
            assertEquals(
                "Expected LOCAL_OR_PRIVATE_WEB for $url",
                ExternalLinkClassification.LOCAL_OR_PRIVATE_WEB,
                classifyExternalLink(url),
            )
        }
    }

    @Test
    fun classifiesSafeNonWebSchemesAndRejectsDangerousOrUnsupportedSchemes() {
        val safeNonWeb = listOf(
            "mailto:eng@orbit.dev",
            "tel:+15551234567",
            "tel:10086",
            "sms:10086",
            "slack://open?team=T123",
        )
        safeNonWeb.forEach { url ->
            assertEquals(
                "Expected NON_WEB_SCHEME for $url",
                ExternalLinkClassification.NON_WEB_SCHEME,
                classifyExternalLink(url),
            )
        }
        val unsupported = listOf(
            "",
            "   ",
            "mailto:",
            "tel:",
            "javascript:alert(1)",
            "data:text/html,<h1>x</h1>",
            "vbscript:msgbox(1)",
            "blob:https://orbit.dev/123",
            "about:blank",
            "file:///Users/dev/orbit/README.md",
            "intent://scan/#Intent;end",
            "content://com.example.provider/secret/1",
            "android.resource://dev.orbit.android/raw/secret",
            "android-app://com.example.app/https/example.com",
            "vscode://file/tmp/a.kt",
            "README:12",
            "README:L12",
            "word:body",
            "https:///missing-host",
        )
        unsupported.forEach { url ->
            assertEquals(
                "Expected UNSUPPORTED for $url",
                ExternalLinkClassification.UNSUPPORTED,
                classifyExternalLink(url),
            )
        }
    }

    @Test
    fun launchOrderProbesNativeAppOnlyForPublicWebOnApi30PlusThenCustomTabsThenSystem() {
        assertEquals(
            listOf(
                ExternalLinkLaunchStep.NATIVE_APP_ONLY,
                ExternalLinkLaunchStep.CUSTOM_TABS,
                ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW,
            ),
            resolveExternalLinkLaunchOrder(
                apiLevel = 30,
                classification = ExternalLinkClassification.PUBLIC_WEB,
                hasCustomTabsProvider = true,
                mode = OrbitExternalLinkMode.SMART,
            ),
        )

        // API 29 lacks FLAG_ACTIVITY_REQUIRE_NON_BROWSER: go straight to Custom Tabs then fallback
        assertEquals(
            listOf(
                ExternalLinkLaunchStep.CUSTOM_TABS,
                ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW,
            ),
            resolveExternalLinkLaunchOrder(
                apiLevel = 29,
                classification = ExternalLinkClassification.PUBLIC_WEB,
                hasCustomTabsProvider = true,
                mode = OrbitExternalLinkMode.SMART,
            ),
        )

        // Without Custom Tabs provider on device, fall back to system browser (never cold WebView)
        assertEquals(
            listOf(
                ExternalLinkLaunchStep.NATIVE_APP_ONLY,
                ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW,
            ),
            resolveExternalLinkLaunchOrder(
                apiLevel = 35,
                classification = ExternalLinkClassification.PUBLIC_WEB,
                hasCustomTabsProvider = false,
                mode = OrbitExternalLinkMode.SMART,
            ),
        )

        // Local/private dev URLs skip native-app probe and open straight in Custom Tabs
        assertEquals(
            listOf(
                ExternalLinkLaunchStep.CUSTOM_TABS,
                ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW,
            ),
            resolveExternalLinkLaunchOrder(
                apiLevel = 35,
                classification = ExternalLinkClassification.LOCAL_OR_PRIVATE_WEB,
                hasCustomTabsProvider = true,
                mode = OrbitExternalLinkMode.SMART,
            ),
        )

        // Safe non-web schemes and explicit external browser bypass both native-app probe and Custom Tabs
        assertEquals(
            listOf(ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW),
            resolveExternalLinkLaunchOrder(
                apiLevel = 35,
                classification = ExternalLinkClassification.NON_WEB_SCHEME,
                hasCustomTabsProvider = true,
                mode = OrbitExternalLinkMode.SMART,
            ),
        )
        // Intranet single-label, .internal, and Tailscale .ts.net hosts skip native-app probe
        for (intranetUrl in listOf("http://devbox/build", "https://git.internal/review", "https://devbox.example.ts.net")) {
            assertEquals(
                listOf(
                    ExternalLinkLaunchStep.CUSTOM_TABS,
                    ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW,
                ),
                resolveExternalLinkLaunchOrder(
                    apiLevel = 35,
                    classification = classifyExternalLink(intranetUrl),
                    hasCustomTabsProvider = true,
                    mode = OrbitExternalLinkMode.SMART,
                ),
            )
        }
        assertEquals(
            listOf(ExternalLinkLaunchStep.SYSTEM_ACTION_VIEW),
            resolveExternalLinkLaunchOrder(
                apiLevel = 35,
                classification = ExternalLinkClassification.PUBLIC_WEB,
                hasCustomTabsProvider = true,
                mode = OrbitExternalLinkMode.EXTERNAL_BROWSER,
            ),
        )
        assertTrue(
            resolveExternalLinkLaunchOrder(
                apiLevel = 35,
                classification = ExternalLinkClassification.UNSUPPORTED,
                hasCustomTabsProvider = true,
                mode = OrbitExternalLinkMode.SMART,
            ).isEmpty(),
        )
    }

    @Test
    fun openStageLinkDelegatesExternalUrlsToRouterAndFallsBackToCopyOnFailure() {
        val uriOpened = mutableListOf<String>()
        val fakeUriHandler = object : UriHandler {
            override fun openUri(uri: String) {
                uriOpened.add(uri)
            }
        }
        val routerCalls = mutableListOf<String>()
        val copyFallbacks = mutableListOf<String>()
        var openedFile: Triple<String, Int?, Int?>? = null

        openStageLink(
            rawHref = "https://acme.feishu.cn/docx/abc123",
            activeCwd = "/repo",
            workspaceFiles = listOf("src/main.rs"),
            uriHandler = fakeUriHandler,
            onOpenWorkspaceFile = { p, s, e -> openedFile = Triple(p, s, e) },
            onCopyFallback = { copyFallbacks.add(it) },
            onOpenExternalUrl = { url ->
                routerCalls.add(url)
                true
            },
        )
        assertEquals(listOf("https://acme.feishu.cn/docx/abc123"), routerCalls)
        assertTrue(uriOpened.isEmpty())
        assertTrue(copyFallbacks.isEmpty())
        assertNull(openedFile)

        // When router returns false, copy fallback is invoked
        openStageLink(
            rawHref = "https://docs.example.com/guide",
            activeCwd = "/repo",
            workspaceFiles = emptyList(),
            uriHandler = fakeUriHandler,
            onOpenWorkspaceFile = null,
            onCopyFallback = { copyFallbacks.add(it) },
            onOpenExternalUrl = { false },
        )
        assertEquals(listOf("https://docs.example.com/guide"), copyFallbacks)

        // Workspace file links still open in Orbit File Preview, never external router
        openStageLink(
            rawHref = "file:///repo/src/main.rs#L10-L20",
            activeCwd = "/repo",
            workspaceFiles = listOf("src/main.rs"),
            uriHandler = fakeUriHandler,
            onOpenWorkspaceFile = { p, s, e -> openedFile = Triple(p, s, e) },
            onCopyFallback = { copyFallbacks.add(it) },
            onOpenExternalUrl = {
                routerCalls.add(it)
                true
            },
        )
        assertEquals(Triple("src/main.rs", 10, 20), openedFile)
        assertEquals(1, routerCalls.size)

        // Safe non-web Markdown links (e.g. tel:) route through external link opener, while README:12 stays a file link
        openStageLink(
            rawHref = "tel:+15551234567",
            activeCwd = "/repo",
            workspaceFiles = emptyList(),
            uriHandler = fakeUriHandler,
            onOpenWorkspaceFile = { p, s, e -> openedFile = Triple(p, s, e) },
            onCopyFallback = { copyFallbacks.add(it) },
            onOpenExternalUrl = { url ->
                routerCalls.add(url)
                true
            },
        )
        assertEquals("tel:+15551234567", routerCalls.last())

        var readmeFile: Triple<String, Int?, Int?>? = null
        openStageLink(
            rawHref = "README:12",
            activeCwd = "/repo",
            workspaceFiles = listOf("README"),
            uriHandler = fakeUriHandler,
            onOpenWorkspaceFile = { p, s, e -> readmeFile = Triple(p, s, e) },
            onCopyFallback = { copyFallbacks.add(it) },
            onOpenExternalUrl = { url ->
                routerCalls.add(url)
                true
            },
        )
        assertEquals(Triple("README", 12, null), readmeFile)

        // Local Android resource schemes MUST be blocked at the Markdown entry point (neither routed nor copied)
        val routerBeforeBlocked = routerCalls.size
        val copyBeforeBlocked = copyFallbacks.size
        for (blocked in listOf(
            "content://com.example.provider/secret/1",
            "android.resource://dev.orbit.android/raw/secret",
            "android-app://com.example.app/https/example.com",
            "intent://scan/#Intent;end",
        )) {
            openStageLink(
                rawHref = blocked,
                activeCwd = "/repo",
                workspaceFiles = emptyList(),
                uriHandler = fakeUriHandler,
                onOpenWorkspaceFile = { p, s, e -> openedFile = Triple(p, s, e) },
                onCopyFallback = { copyFallbacks.add(it) },
                onOpenExternalUrl = { url ->
                    routerCalls.add(url)
                    true
                },
            )
        }
        assertEquals(routerBeforeBlocked, routerCalls.size)
        assertEquals(copyBeforeBlocked, copyFallbacks.size)
    }
}
