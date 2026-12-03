package dev.orbit.android

import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.resolveScopedHostCwd
import dev.orbit.android.ui.composer.COMPOSER_LONG_PRESS_DURATION_MS
import dev.orbit.android.ui.composer.modelSupportsFastMode
import dev.orbit.android.ui.sheets.SettingsDestination
import dev.orbit.android.ui.sheets.matchesGitDiscardConfirmation
import dev.orbit.android.ui.sheets.searchOrbitSettings
import dev.orbit.android.ui.stage.StageLinkTargetKind
import dev.orbit.android.ui.stage.computeOlderPrefetchThresholdRows
import dev.orbit.android.ui.stage.isHiddenWakeupLabel
import dev.orbit.android.ui.stage.parseStageLinkTarget
import dev.orbit.android.ui.stage.resolveStageFileLinkPath
import dev.orbit.android.ui.stage.resolveStepFoldSlice
import dev.orbit.android.ui.theme.OrbitSubagentAvatarRoster
import dev.orbit.android.ui.theme.assignOrbitSubagentAvatars
import dev.orbit.android.ui.theme.orbitSubagentAvatarForSeed
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiProviderModelSpec
import uniffi.orbit_ffi_uniffi.FfiTimelineItem

class HarmonyParityLogicTest {

    @Test
    fun stageLinkLogicParsesExternalEditorFilePathsAndBlocksXssSchemes() {
        val web = parseStageLinkTarget("https://orbit.dev/docs")
        assertNotNull(web)
        assertEquals(StageLinkTargetKind.EXTERNAL, web!!.kind)

        val mail = parseStageLinkTarget("mailto:team@orbit.dev")
        assertNotNull(mail)
        assertEquals(StageLinkTargetKind.EXTERNAL, mail!!.kind)

        val fileRange = parseStageLinkTarget("file:///Users/dev/orbit/src/main.rs#L12-L40")
        assertNotNull(fileRange)
        assertEquals(StageLinkTargetKind.FILE, fileRange!!.kind)
        assertEquals("/Users/dev/orbit/src/main.rs", fileRange.rawPath)
        assertEquals(12, fileRange.startLine)
        assertEquals(40, fileRange.endLine)

        val vscode = parseStageLinkTarget("vscode://file/Users/dev/orbit/App.kt:25:4")
        assertNotNull(vscode)
        assertEquals(StageLinkTargetKind.FILE, vscode!!.kind)
        assertEquals(25, vscode.startLine)

        val cursor = parseStageLinkTarget("cursor://file/Users/dev/orbit/View.swift#L7")
        assertNotNull(cursor)
        assertEquals(StageLinkTargetKind.FILE, cursor!!.kind)
        assertEquals(7, cursor.startLine)

        val zed = parseStageLinkTarget("zed://file/Users/dev/orbit/lib.rs:99")
        assertNotNull(zed)
        assertEquals(StageLinkTargetKind.FILE, zed!!.kind)
        assertEquals(99, zed.startLine)

        val relative = parseStageLinkTarget("apps/android/Main.kt#18")
        assertNotNull(relative)
        assertEquals(StageLinkTargetKind.FILE, relative!!.kind)
        assertEquals("apps/android/Main.kt", relative.rawPath)
        assertEquals(18, relative.startLine)

        // Strictly reject dangerous schemes
        assertNull(parseStageLinkTarget("javascript:alert(1)"))
        assertNull(parseStageLinkTarget("data:text/html,<script>alert(1)</script>"))
        assertNull(parseStageLinkTarget("vbscript:msgbox(1)"))
        assertNull(parseStageLinkTarget("blob:https://example.com/123"))
        assertNull(parseStageLinkTarget("about:blank"))

        // Resolve absolute path under workspace root to workspace-relative path
        val resolved = resolveStageFileLinkPath(
            rawPath = "/Users/dev/orbit/apps/android/Main.kt",
            activeCwd = "/Users/dev/orbit",
        )
        assertEquals("apps/android/Main.kt", resolved)
    }

    @Test
    fun stagePrefetchThresholdAndWakeupFilterMatchHarmonyContract() {
        assertEquals(8, computeOlderPrefetchThresholdRows(0))
        assertEquals(6, computeOlderPrefetchThresholdRows(2))
        assertEquals(10, computeOlderPrefetchThresholdRows(10))
        assertEquals(14, computeOlderPrefetchThresholdRows(40))

        assertTrue(isHiddenWakeupLabel(""))
        assertTrue(isHiddenWakeupLabel("   "))
        assertTrue(isHiddenWakeupLabel("Waiting for background task"))
        assertTrue(isHiddenWakeupLabel("Resumed from background task"))
        assertTrue(isHiddenWakeupLabel("已从后台任务恢复"))
        assertFalse(isHiddenWakeupLabel("Scheduled cron run"))

        fun dummyThoughts(count: Int): List<FfiTimelineItem> = List(count) { i ->
            FfiTimelineItem.AssistantThinking(
                seq = (i + 1).toULong(),
                itemId = "th-$i",
                text = "step $i",
                headline = "Thinking $i",
                timestampMs = null,
            )
        }

        // Groups <= 12 flow inline; > 12 show latest 8 unless explicitly expanded
        val small = resolveStepFoldSlice(
            items = dummyThoughts(10),
            foldHint = null,
            earlierStepsRevealed = false,
        )
        assertEquals(0, small.hiddenCount)
        assertEquals(0, small.startIndex)
        assertFalse(small.isCollapsible)

        val largeCollapsed = resolveStepFoldSlice(
            items = dummyThoughts(15),
            foldHint = null,
            earlierStepsRevealed = false,
        )
        assertEquals(7, largeCollapsed.hiddenCount)
        assertEquals(7, largeCollapsed.startIndex)
        assertTrue(largeCollapsed.isCollapsible)

        val largeExpanded = resolveStepFoldSlice(
            items = dummyThoughts(15),
            foldHint = null,
            earlierStepsRevealed = true,
        )
        assertEquals(0, largeExpanded.hiddenCount)
        assertEquals(0, largeExpanded.startIndex)
        assertTrue(largeExpanded.isCollapsible)
    }

    @Test
    fun composerLongPressDurationAndFastModeGateMatchDesktopHarmony() {
        assertEquals(300L, COMPOSER_LONG_PRESS_DURATION_MS)

        val fastCapableSpec = FfiProviderModelSpec(
            id = "claude-sonnet",
            label = "Claude Sonnet",
            description = "",
            isDefault = false,
            defaultEffort = null,
            thinkingOptions = emptyList(),
            supportsFastMode = true,
        )
        val noFastSpec = fastCapableSpec.copy(supportsFastMode = false)

        assertTrue(modelSupportsFastMode(FfiProviderKind.CLAUDE_CODE, fastCapableSpec))
        assertTrue(modelSupportsFastMode(FfiProviderKind.CODEX, fastCapableSpec))
        assertFalse(modelSupportsFastMode(FfiProviderKind.CLAUDE_CODE, noFastSpec))
        // Always hidden for Antigravity/Gemini regardless of spec
        assertFalse(modelSupportsFastMode(FfiProviderKind.ANTIGRAVITY, fastCapableSpec))
        assertFalse(modelSupportsFastMode(FfiProviderKind.ACP, fastCapableSpec))
    }

    @Test
    fun gitDiscardConfirmationPreservesLiteralTrailingSpaces() {
        assertTrue(matchesGitDiscardConfirmation("docs/report.txt ", "report.txt "))
        assertTrue(matchesGitDiscardConfirmation("docs/report.txt ", "docs/report.txt "))
        // Trimmed input MUST NOT match a filename with a real trailing space
        assertFalse(matchesGitDiscardConfirmation("docs/report.txt ", "report.txt"))
        assertFalse(matchesGitDiscardConfirmation("docs/report.txt", "report.txt "))
    }

    @Test
    fun settingsSearchSupportsTrilingualQueriesAndPrunesPersonalAgent() {
        val enHits = searchOrbitSettings("sandbox")
        assertTrue(enHits.any { it.entry.destination == SettingsDestination.SANDBOX })

        val zhHits = searchOrbitSettings("沙箱")
        assertTrue(zhHits.any { it.entry.destination == SettingsDestination.SANDBOX })

        val jaHits = searchOrbitSettings("サンドボックス")
        assertTrue(jaHits.any { it.entry.destination == SettingsDestination.SANDBOX })

        val guardianHits = searchOrbitSettings("guardian")
        assertTrue(guardianHits.any { it.entry.destination == SettingsDestination.PERMISSIONS_GUARDIAN })

        val mcpHits = searchOrbitSettings("mcp")
        assertTrue(mcpHits.any { it.entry.destination == SettingsDestination.MCP })

        // Verify Personal Agent standalone settings page was pruned (H-54)
        val destinations = SettingsDestination.entries.map { it.name }
        assertFalse(destinations.any { it.contains("PERSONAL_AGENT") || it.contains("ROUTER") })
    }

    @Test
    fun subagentAvatarRosterDeterministicallyAssignsUniqueSiblings() {
        assertEquals(24, OrbitSubagentAvatarRoster.size)
        // Exact FNV-1a 32-bit unsigned parity with Desktop `subagent-avatar.ts` (including bit-31 & non-BMP seeds)
        assertEquals("emperor-penguin", orbitSubagentAvatarForSeed("").id)
        assertEquals("emperor-penguin", orbitSubagentAvatarForSeed("   ").id)
        assertEquals("emperor-penguin", orbitSubagentAvatarForSeed("subagent").id)
        assertEquals("giant-panda", orbitSubagentAvatarForSeed("hello").id)
        assertEquals("barn-owl", orbitSubagentAvatarForSeed("🚀-worker").id)
        assertEquals("harbor-seal", orbitSubagentAvatarForSeed("中文代理").id)
        assertEquals("red-panda", orbitSubagentAvatarForSeed("subagent-1").id)

        val seeds = (1..24).map { "subagent-$it" }
        val assigned = assignOrbitSubagentAvatars(seeds)
        assertEquals(24, assigned.size)
        assertEquals(24, assigned.values.map { it.id }.toSet().size)
        // Deterministic across repeated calls, permutations, and duplicate seeds
        assertEquals(assigned, assignOrbitSubagentAvatars(seeds))
        assertEquals(assigned, assignOrbitSubagentAvatars(seeds.reversed()))
        assertEquals(assigned, assignOrbitSubagentAvatars(seeds + seeds.take(5)))
    }

    @Test
    fun hostSelectionEpochAndScopedCwdIsolationEnforceMultiHostBoundaries() {
        val s0 = OrbitUiState(selectedHostId = null, hostSelectionEpoch = 0L, activeCwd = "/work/a")
        assertEquals(0L, s0.nextHostSelectionEpoch(null))
        assertEquals(1L, s0.nextHostSelectionEpoch("host-a"))

        val s1 = s0.copy(selectedHostId = "host-a", hostSelectionEpoch = s0.nextHostSelectionEpoch("host-a"))
        assertEquals(1L, s1.hostSelectionEpoch)
        assertEquals(1L, s1.nextHostSelectionEpoch("host-a"))
        assertEquals(2L, s1.nextHostSelectionEpoch("host-b"))
        assertEquals(2L, s1.nextHostSelectionEpoch(null))

        // Scoped cwd resolution: falls back to activeCwd ONLY for selected host
        assertEquals("/work/a", resolveScopedHostCwd("host-a", "/work/a", null, null))
        assertEquals("/work/a", resolveScopedHostCwd("host-a", "/work/a", "host-a", null))
        assertEquals("/work/a", resolveScopedHostCwd("host-a", "/work/a", "host-a", "   "))
        assertNull(resolveScopedHostCwd("host-a", "/work/a", "host-b", null))
        assertNull(resolveScopedHostCwd("host-a", "/work/a", "host-b", "   "))
        assertEquals("/work/b ", resolveScopedHostCwd("host-a", "/work/a", "host-b", "/work/b "))
    }
}
