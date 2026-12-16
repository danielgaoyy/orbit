package dev.orbit.android

import dev.orbit.android.store.OrbitFormatters
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.parseStepDisplayModeStorage
import dev.orbit.android.store.resolveCoalesceExplorationToggle
import dev.orbit.android.store.resolveScopedHostCwd
import dev.orbit.android.store.toCoalesceExploration
import dev.orbit.android.store.toStorageSlug
import dev.orbit.android.ui.composer.COMPOSER_LONG_PRESS_DURATION_MS
import dev.orbit.android.ui.composer.modelSupportsFastMode
import dev.orbit.android.ui.sheets.MobileQuotaErrorCategory
import dev.orbit.android.ui.sheets.MobileQuotaWindowKind
import dev.orbit.android.ui.sheets.MobileUsageBreakdownKind
import dev.orbit.android.ui.sheets.ArchivedSessionProjectionInput
import dev.orbit.android.ui.sheets.ArchivedTimeBucket
import dev.orbit.android.ui.sheets.SettingsDestination
import dev.orbit.android.ui.sheets.classifyArchivedTimeBucket
import dev.orbit.android.ui.sheets.projectArchivedSessions
import dev.orbit.android.ui.sheets.activeWorkspaceConflicts
import dev.orbit.android.ui.sheets.buildMobileBreakdownRows
import dev.orbit.android.ui.sheets.buildMobileSpendOverview
import dev.orbit.android.ui.sheets.matchesGitDiscardConfirmation
import dev.orbit.android.ui.sheets.projectMobileQuotas
import dev.orbit.android.ui.sheets.searchOrbitSettings
import dev.orbit.android.ui.shell.OrbitHeaderDegradedTone
import dev.orbit.android.ui.shell.OrbitHeaderDisplayInput
import dev.orbit.android.ui.shell.OrbitHeaderMode
import dev.orbit.android.ui.shell.OrbitHeaderSubtitleKind
import dev.orbit.android.ui.shell.OrbitHeaderTitleAction
import dev.orbit.android.ui.shell.OrbitHeaderTitleKind
import dev.orbit.android.ui.shell.resolveOrbitHeaderDisplayModel
import dev.orbit.android.ui.stage.STEP_GROUP_AUTO_COLLAPSE_DELAY_MS
import dev.orbit.android.ui.stage.StageDisplayRow
import dev.orbit.android.ui.stage.StageLinkTargetKind
import dev.orbit.android.ui.stage.cleanDelegatedDirectiveText
import dev.orbit.android.ui.stage.computeOlderPrefetchThresholdRows
import dev.orbit.android.ui.stage.computeStepGroupAutoCollapseHold
import dev.orbit.android.ui.stage.hasProviderSubagentTurnContent
import dev.orbit.android.ui.stage.isAgentMessageDelegatedBubble
import dev.orbit.android.ui.stage.isDirectImagePreviewPath
import dev.orbit.android.ui.stage.isHiddenWakeupLabel
import dev.orbit.android.ui.stage.isProjectedProviderSubagentPromptOnly
import dev.orbit.android.ui.stage.isStepGroupAutoExpandCandidate
import dev.orbit.android.ui.stage.parseStageLinkTarget
import dev.orbit.android.ui.stage.projectTurnsToStageRows
import dev.orbit.android.ui.stage.resolveManagedChildSubagents
import dev.orbit.android.ui.stage.resolveSessionSubagents
import dev.orbit.android.ui.stage.resolveStageFileLinkPath
import dev.orbit.android.ui.stage.resolveStepFoldSlice
import dev.orbit.android.ui.stage.resolveStepGroupEffectiveExpanded
import dev.orbit.android.ui.stage.sanitizedProviderFallbackPrompt
import dev.orbit.android.ui.stage.shouldRenderUserPromptAsDelegatedDirective
import dev.orbit.android.ui.stage.visibleAgentMessageDeliveryStatus
import dev.orbit.android.ui.theme.OrbitSubagentAvatarRoster
import dev.orbit.android.ui.theme.assignOrbitSubagentAvatars
import dev.orbit.android.ui.theme.orbitSubagentAvatarForSeed
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiAgentMessageDeliveryStatus
import uniffi.orbit_ffi_uniffi.FfiAgentMessageKind
import uniffi.orbit_ffi_uniffi.FfiAgentMessageVisibility
import uniffi.orbit_ffi_uniffi.FfiAgentStage
import uniffi.orbit_ffi_uniffi.FfiPermissionCheckpointRef
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiHostCard
import uniffi.orbit_ffi_uniffi.FfiHostDetail
import uniffi.orbit_ffi_uniffi.FfiHostRouteMode
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiProviderModelSpec
import uniffi.orbit_ffi_uniffi.FfiProviderQuota
import uniffi.orbit_ffi_uniffi.FfiProviderSubagentDescriptor
import uniffi.orbit_ffi_uniffi.FfiProviderSubagentStatus
import uniffi.orbit_ffi_uniffi.FfiQuotaDepletionForecast
import uniffi.orbit_ffi_uniffi.FfiQuotaProbeStatus
import uniffi.orbit_ffi_uniffi.FfiQuotaWindow
import uniffi.orbit_ffi_uniffi.FfiSessionInsights
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiSessionSubagentEntry
import uniffi.orbit_ffi_uniffi.FfiStageTurn
import uniffi.orbit_ffi_uniffi.FfiStepDisplayMode
import uniffi.orbit_ffi_uniffi.FfiTimelineItem
import uniffi.orbit_ffi_uniffi.FfiToolStatus
import uniffi.orbit_ffi_uniffi.FfiTurnLiveSegment
import uniffi.orbit_ffi_uniffi.FfiTurnWorkCounts
import uniffi.orbit_ffi_uniffi.FfiUsageDailyPoint
import uniffi.orbit_ffi_uniffi.FfiUsageInsightsSnapshot
import uniffi.orbit_ffi_uniffi.FfiUsageModelBreakdown
import uniffi.orbit_ffi_uniffi.FfiUsageProjectBreakdown
import uniffi.orbit_ffi_uniffi.FfiWorkSummaryResult
import uniffi.orbit_ffi_uniffi.FfiWorkspaceEvent
import uniffi.orbit_ffi_uniffi.FfiWorkspaceEventKind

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

        // Direct raster image preview classification (excludes SVG which daemon serves as XML text)
        assertTrue(isDirectImagePreviewPath("screenshots/home.PNG"))
        assertTrue(isDirectImagePreviewPath("assets/banner.webp?v=2"))
        assertTrue(isDirectImagePreviewPath("captures/img.heic"))
        assertFalse(isDirectImagePreviewPath("icons/logo.svg"))
        assertFalse(isDirectImagePreviewPath("apps/android/Main.kt"))
        assertFalse(isDirectImagePreviewPath(""))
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

        assertTrue(searchOrbitSettings("archived").any { it.entry.destination == SettingsDestination.ARCHIVED_SESSIONS })
        assertTrue(searchOrbitSettings("归档").any { it.entry.destination == SettingsDestination.ARCHIVED_SESSIONS })
        assertTrue(searchOrbitSettings("アーカイブ").any { it.entry.destination == SettingsDestination.ARCHIVED_SESSIONS })

        // Verify Personal Agent standalone settings page was pruned (H-54)
        val destinations = SettingsDestination.entries.map { it.name }
        assertFalse(destinations.any { it.contains("PERSONAL_AGENT") || it.contains("ROUTER") })
    }

    @Test
    fun archivedSessionsProjectionClassifiesTimeBucketsAndScopesFilters() {
        val utc = java.time.ZoneOffset.UTC
        val nowMs = java.time.Instant.parse("2025-04-14T12:00:00Z").toEpochMilli()

        assertEquals(
            ArchivedTimeBucket.TODAY,
            classifyArchivedTimeBucket(
                java.time.Instant.parse("2025-04-14T00:00:01Z").toEpochMilli(),
                nowMs = nowMs,
                zoneId = utc,
            ),
        )
        assertEquals(
            ArchivedTimeBucket.THIS_WEEK,
            classifyArchivedTimeBucket(
                java.time.Instant.parse("2025-04-08T00:00:00Z").toEpochMilli(),
                nowMs = nowMs,
                zoneId = utc,
            ),
        )
        assertEquals(
            ArchivedTimeBucket.EARLIER,
            classifyArchivedTimeBucket(
                java.time.Instant.parse("2025-04-07T23:59:59Z").toEpochMilli(),
                nowMs = nowMs,
                zoneId = utc,
            ),
        )
        assertEquals(ArchivedTimeBucket.EARLIER, classifyArchivedTimeBucket(null, nowMs = nowMs, zoneId = utc))

        val items = listOf(
            ArchivedSessionProjectionInput(
                id = "h1::a1",
                hostId = "h1",
                hostCompactLabel = "MacBook",
                hostDisplayName = "MacBook Pro",
                hostname = "mbp.local",
                agentId = "a1",
                title = "Refactor auth flow",
                cwd = "/Users/dev/Code/orbit",
                providerLabel = "Claude Code",
                timestampMs = java.time.Instant.parse("2025-04-14T10:00:00Z").toEpochMilli(),
            ),
            ArchivedSessionProjectionInput(
                id = "h1::a2",
                hostId = "h1",
                hostCompactLabel = "MacBook",
                hostDisplayName = "MacBook Pro",
                hostname = "mbp.local",
                agentId = "a2",
                title = "Fix mobile drawer",
                cwd = "/Users/dev/Code/alpha",
                providerLabel = "Codex",
                timestampMs = java.time.Instant.parse("2025-04-10T09:00:00Z").toEpochMilli(),
            ),
            ArchivedSessionProjectionInput(
                id = "h2::a3",
                hostId = "h2",
                hostCompactLabel = "Linux",
                hostDisplayName = "Linux Box",
                hostname = "linux.internal",
                agentId = "a3",
                title = "Benchmark relay",
                cwd = "/home/dev/relay-lab",
                providerLabel = "Codex",
                timestampMs = java.time.Instant.parse("2025-03-20T08:00:00Z").toEpochMilli(),
            ),
        )

        val allProj = projectArchivedSessions(
            items = items,
            query = "",
            hostFilterId = "",
            projectFilter = "",
            validHostIds = setOf("h1", "h2"),
            nowMs = nowMs,
            zoneId = utc,
        )
        assertEquals(3, allProj.totalCount)
        assertEquals(3, allProj.filteredCount)
        assertEquals(listOf("alpha", "orbit", "relay-lab"), allProj.projectOptions)
        assertEquals(
            listOf(ArchivedTimeBucket.TODAY, ArchivedTimeBucket.THIS_WEEK, ArchivedTimeBucket.EARLIER),
            allProj.sections.map { it.bucket },
        )

        // Switching to h1 drops stale project filter "relay-lab"
        val hostScoped = projectArchivedSessions(
            items = items,
            query = "",
            hostFilterId = "h1",
            projectFilter = "relay-lab",
            validHostIds = setOf("h1", "h2"),
            nowMs = nowMs,
            zoneId = utc,
        )
        assertEquals("h1", hostScoped.effectiveHostFilterId)
        assertEquals("", hostScoped.effectiveProjectFilter)
        assertEquals(listOf("alpha", "orbit"), hostScoped.projectOptions)
        assertEquals(listOf("h1::a1", "h1::a2"), hostScoped.filteredIds)

        // Combined query + project filter
        val queried = projectArchivedSessions(
            items = items,
            query = "codex",
            hostFilterId = "",
            projectFilter = "alpha",
            validHostIds = setOf("h1", "h2"),
            nowMs = nowMs,
            zoneId = utc,
        )
        assertEquals(listOf("h1::a2"), queried.filteredIds)
        assertEquals(listOf(ArchivedTimeBucket.THIS_WEEK), queried.sections.map { it.bucket })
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

    @Test
    fun providerSubagentTurnsProjectThroughCanonicalStageRowsAndGuardSyntheticPrompt() {
        val zeroCounts = FfiTurnWorkCounts(
            editedFileCount = 0u,
            createdFileCount = 0u,
            commandCount = 0u,
            readFileCount = 0u,
            searchCount = 0u,
            subagentCount = 0u,
            mcpServerCount = 0u,
            otherToolCount = 0u,
            thoughtCount = 0u,
            narrationCount = 0u,
            actionSteps = 0u,
            totalSteps = 0u,
            failedCount = 0u,
            deniedCount = 0u,
            unrecoveredFailureCount = 0u,
            additions = 0u,
            deletions = 0u,
        )
        val syntheticPrompt = FfiTimelineItem.UserPrompt(
            seq = 0uL,
            messageId = "sub_prompt_prov-1",
            text = "Audit Android Stage",
            displayText = "Audit Android Stage",
            slashDirective = null,
            badges = emptyList(),
            inferredBadges = emptyList(),
            blocks = emptyList(),
            timestampMs = null,
        )
        val syntheticOnlyTurn = FfiStageTurn(
            key = "turn-0",
            turnIndex = 0u,
            anchorSeq = 0uL,
            userPrompt = syntheticPrompt,
            agentMessage = null,
            isCompactionCommand = false,
            foldedSteps = emptyList(),
            workCounts = zeroCounts,
            workSummaryLabel = "",
            workSummaryLiveLabel = "",
            workSummaryLiveDetail = null,
            workSummaryIncludesFailure = false,
            thoughtDurationMs = null,
            workDurationMs = null,
            turnDurationMs = null,
            terminalReply = null,
            lastAssistantReply = null,
            notices = emptyList(),
            compactions = emptyList(),
            liveSegments = emptyList(),
            turnDiffs = emptyList(),
            hasError = false,
            hasUnrecoveredError = false,
            hasActiveItem = false,
            startedAtMs = null,
            completedAtMs = null,
            latestActivityMs = null,
            latestVisibleProgressMs = null,
        )
        assertFalse(hasProviderSubagentTurnContent(listOf(syntheticOnlyTurn)))
        assertTrue(isProjectedProviderSubagentPromptOnly(listOf(syntheticOnlyTurn), "prov-1"))
        assertFalse(isProjectedProviderSubagentPromptOnly(listOf(syntheticOnlyTurn), "prov-other"))

        val replyItem = FfiTimelineItem.AssistantMessage(
            seq = 2uL,
            itemId = "reply-1",
            text = "Subagent reuses canonical StageDisplayRow.",
            streaming = false,
            blocks = emptyList(),
            timestampMs = 1_700_000_000_000L,
        )
        val populatedTurn = syntheticOnlyTurn.copy(
            anchorSeq = 1uL,
            userPrompt = syntheticPrompt.copy(seq = 1uL, messageId = "msg-1"),
            terminalReply = replyItem,
            lastAssistantReply = replyItem,
            liveSegments = listOf(FfiTurnLiveSegment.AssistantMessage(key = "seg-1", item = replyItem)),
            hasVisibleBody = true,
        )
        assertTrue(hasProviderSubagentTurnContent(listOf(populatedTurn)))
        assertFalse(isProjectedProviderSubagentPromptOnly(listOf(populatedTurn), "prov-1"))

        val rows = projectTurnsToStageRows(
            turns = listOf(populatedTurn),
            activeTurnKey = null,
            isAgentBusy = false,
        )
        val promptRow = rows.filterIsInstance<StageDisplayRow.Prompt>().single()
        assertEquals(0u, promptRow.turnIndex)
        assertTrue(rows.any { it is StageDisplayRow.MarkdownBlock })

        val paginatedTurn = populatedTurn.copy(key = "turn-2", turnIndex = 2u, anchorSeq = 20uL)
        val paginatedPromptRow = projectTurnsToStageRows(
            turns = listOf(paginatedTurn),
            activeTurnKey = null,
            isAgentBusy = false,
        ).filterIsInstance<StageDisplayRow.Prompt>().single()
        assertEquals(2u, paginatedPromptRow.turnIndex)
    }

    @Test
    fun sanitizedProviderFallbackPromptFiltersPlaceholderProviderLabels() {
        assertNull(sanitizedProviderFallbackPrompt(null))
        assertNull(sanitizedProviderFallbackPrompt("   "))
        assertNull(sanitizedProviderFallbackPrompt("Codex"))
        assertNull(sanitizedProviderFallbackPrompt("Claude Code"))
        assertNull(sanitizedProviderFallbackPrompt("Antigravity"))
        assertNull(sanitizedProviderFallbackPrompt("Gemini CLI"))
        assertEquals(
            "Inspect Android stage parity",
            sanitizedProviderFallbackPrompt("  Inspect Android stage parity  "),
        )
    }

    @Test
    fun resolveManagedAndSessionSubagentsPreserveCrossHostChildrenAndProviderSubagents() {
        fun makeHost(id: String) = FfiHostCard(
            hostId = id,
            displayName = id,
            hostname = id,
            customName = null,
            sshAlias = null,
            routeMode = FfiHostRouteMode.AUTO,
            remoteDaemonPort = 6868u,
            customDirectEndpoint = null,
            viaSshTunnel = false,
            lastPingMs = null,
            daemonVersion = null,
            daemonProtocolVersion = 1u,
            clientProtocolVersion = 1u,
            osArch = null,
            daemonPubkeyB64 = "",
            directEndpoints = emptyList(),
            relayUrl = null,
            connectionState = FfiConnectionState.ONLINE_DIRECT,
            lastError = null,
            availableProviders = emptyList(),
            workspaceCount = 0u,
            agentCount = 0u,
            pendingApprovalCount = 0u,
            supportsServerQueue = false,
            isLocal = false,
            meshParticipate = true,
        )

        fun makeAgent(
            id: String,
            parentAgentId: String? = null,
            parentHostId: String? = null,
            archivedAt: String? = null,
            isRunning: Boolean = false,
            isAwaitingPermission: Boolean = false,
        ) = FfiAgentCard(
            agentId = id,
            workspaceId = "ws-1",
            cwd = "/repo/orbit",
            title = "Agent $id",
            provider = FfiProviderKind.CODEX,
            providerLabel = "Codex",
            model = null,
            effort = null,
            fastMode = false,
            mode = FfiSessionMode.Default,
            statusLabel = if (isRunning) "running" else "idle",
            isRunning = isRunning,
            hasBackgroundTasks = false,
            hasArmedTimers = false,
            hasRunningSubagents = false,
            hasPendingAsyncWork = false,
            isAwaitingPermission = isAwaitingPermission,
            parentAgentId = parentAgentId,
            parentHostId = parentHostId,
            archivedAtRfc3339 = archivedAt,
            handle = null,
            clusterSuggestion = null,
            worktreeBranch = null,
            taskSummary = null,
            forkedFromAgentId = null,
            forkedAtSeq = null,
            acpAgentId = null,
            attentionLabel = null,
            latestSeq = 1u,
            createdAtRfc3339 = "2026-12-05T00:00:00Z",
            lastHumanPromptAtRfc3339 = "2026-12-05T00:00:00Z",
            updatedAtRfc3339 = "2026-12-05T00:00:00Z",
            isPinned = false,
            seenSeq = 1u,
            isUnread = false,
            queuedPrompts = emptyList(),
            labels = emptyMap(),
            isPersonalRouter = false,
        )

        fun makeDetail(
            hostId: String,
            agents: List<FfiAgentCard>,
            providerSubagents: Map<String, List<FfiProviderSubagentDescriptor>> = emptyMap(),
        ) = FfiHostDetail(
            revision = 1u,
            host = makeHost(hostId),
            discoveredProjects = emptyList(),
            directoryListing = null,
            providerCatalogs = emptyList(),
            workspaces = emptyList(),
            agents = agents,
            archivedAgents = emptyList(),
            lastCreatedAgentId = null,
            replacedOptimisticAgents = emptyMap(),
            quotas = emptyList(),
            terminals = emptyList(),
            activeTerminalId = null,
            activeTerminalSlot = 0u,
            schedules = emptyList(),
            providerSubagents = providerSubagents,
            gitReposByCwd = emptyMap(),
            workspaceBoards = emptyMap(),
            workspaceEvents = emptyMap(),
            workspaceOrganizeStatus = emptyMap(),
            acpAgents = emptyList(),
            artifacts = emptyList(),
            conditionalTimers = emptyList(),
            goalRuns = emptyList(),
            monitorWatches = emptyList(),
            workflowRuns = emptyList(),
        )

        val localParent = makeAgent("parent-1", isRunning = true)
        val localChild = makeAgent("child-local", parentAgentId = "parent-1", isRunning = true)
        val archivedChild = makeAgent(
            "child-archived",
            parentAgentId = "parent-1",
            archivedAt = "2026-12-05T01:00:00Z",
        )
        val remoteChild = makeAgent(
            "child-remote",
            parentAgentId = "parent-1",
            parentHostId = "host-a",
            isAwaitingPermission = true,
        )
        val unrelatedRemoteChild = makeAgent(
            "child-other",
            parentAgentId = "parent-1",
            parentHostId = "host-b",
        )
        val provDesc = FfiProviderSubagentDescriptor(
            subagentId = "prov-1",
            parentAgentId = "parent-1",
            parentSubagentId = null,
            title = "Codebase Auditor",
            subtitle = "Codex",
            status = FfiProviderSubagentStatus.RUNNING,
            createdAtRfc3339 = "2026-12-05T00:00:00Z",
            updatedAtRfc3339 = "2026-12-05T00:01:00Z",
        )

        val hostADetail = makeDetail(
            hostId = "host-a",
            agents = listOf(localParent, localChild, archivedChild),
            providerSubagents = mapOf("parent-1" to listOf(provDesc)),
        )
        val hostBDetail = makeDetail(
            hostId = "host-b",
            agents = listOf(remoteChild, unrelatedRemoteChild),
        )
        val ui = OrbitUiState(
            selectedHostId = "host-a",
            selectedAgentId = "parent-1",
            isNewSessionMode = false,
            hostDetail = hostADetail,
            hostDetailsByHostId = mapOf("host-a" to hostADetail, "host-b" to hostBDetail),
        )

        val managed = resolveManagedChildSubagents(ui, "host-a", "parent-1")
        assertEquals(2, managed.size)
        assertEquals("host-a" to "child-local", managed[0].hostId to managed[0].agent.agentId)
        assertEquals("host-b" to "child-remote", managed[1].hostId to managed[1].agent.agentId)

        val sessionSubs = resolveSessionSubagents(ui)
        assertEquals(3, sessionSubs.size)
        val remoteEntry = sessionSubs.first { it.childAgentId == "child-remote" }
        assertEquals("host-b", remoteEntry.hostId)
        assertEquals("host-a", remoteEntry.parentHostId)
        assertTrue(remoteEntry.isAwaitingPermission)

        val provEntry = sessionSubs.first { it.providerSubagentId == "prov-1" }
        assertEquals("host-a", provEntry.hostId)
        assertEquals("", provEntry.promptPreview)
        assertEquals(FfiToolStatus.RUNNING, provEntry.status)

        // Archived managed children (in either `archivedAgents` or `agents` with archivedAt)
        // must NOT reappear via `insights.subagents`, while unknown historical insights stay visible.
        val archivedSplitChild = makeAgent(
            "child-archived-split",
            parentAgentId = "parent-1",
            archivedAt = "2026-12-05T02:00:00Z",
        )
        val hostAWithArchived = hostADetail.copy(archivedAgents = listOf(archivedSplitChild))
        val stageWithInsights = FfiAgentStage(
            revision = 2uL,
            hostId = "host-a",
            agent = localParent,
            turns = emptyList(),
            pendingPermissions = emptyList(),
            pendingQuestions = emptyList(),
            sessionTurnDiffs = emptyList(),
            insights = FfiSessionInsights(
                subagents = listOf(
                    FfiSessionSubagentEntry(
                        id = "call_arch_1",
                        role = "Archived Inline",
                        promptPreview = "done",
                        status = FfiToolStatus.COMPLETED,
                        childAgentId = "child-archived",
                        providerSubagentId = null,
                        lastSeq = 1uL,
                        hostId = "host-a",
                    ),
                    FfiSessionSubagentEntry(
                        id = "call_arch_2",
                        role = "Archived Split",
                        promptPreview = "done",
                        status = FfiToolStatus.COMPLETED,
                        childAgentId = "child-archived-split",
                        providerSubagentId = null,
                        lastSeq = 2uL,
                        hostId = null,
                    ),
                    FfiSessionSubagentEntry(
                        id = "call_hist_1",
                        role = "Historical Codex",
                        promptPreview = "past run",
                        status = FfiToolStatus.COMPLETED,
                        childAgentId = "ag_unknown_historical",
                        providerSubagentId = null,
                        lastSeq = 3uL,
                        hostId = "host-a",
                    ),
                ),
                backgroundTasks = emptyList(),
                touchedFiles = emptyList(),
                detectedLocalUrls = emptyList(),
            ),
            latestSeq = 3uL,
        )
        val uiWithInsights = ui.copy(
            hostDetail = hostAWithArchived,
            hostDetailsByHostId = mapOf("host-a" to hostAWithArchived, "host-b" to hostBDetail),
            agentStage = stageWithInsights,
        )
        val resolvedWithInsights = resolveSessionSubagents(uiWithInsights)
        assertFalse(resolvedWithInsights.any { it.childAgentId == "child-archived" })
        assertFalse(resolvedWithInsights.any { it.childAgentId == "child-archived-split" })
        assertTrue(resolvedWithInsights.any { it.childAgentId == "ag_unknown_historical" })
    }

    @Test
    fun headerDisplayModelEnforcesSilentWhenHealthyAndUnifiedStates() {
        val unpaired = resolveOrbitHeaderDisplayModel(OrbitHeaderDisplayInput(hasPairedHosts = false))
        assertEquals(OrbitHeaderMode.UNPAIRED, unpaired.mode)
        assertEquals(OrbitHeaderTitleKind.ORBIT, unpaired.titleKind)
        assertEquals(OrbitHeaderSubtitleKind.NONE, unpaired.subtitleKind)
        assertEquals(OrbitHeaderDegradedTone.NONE, unpaired.degradedTone)
        assertEquals(OrbitHeaderTitleAction.PAIR_HOST, unpaired.titleAction)
        assertFalse(unpaired.allowsScrollDivider)
        assertFalse(unpaired.showsOverviewButton)

        val draft = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                isDraft = true,
                activeCwd = "/Users/dev/orbit",
                hostName = "MacBook",
                hostCount = 2,
            ),
        )
        assertEquals(OrbitHeaderMode.DRAFT, draft.mode)
        assertEquals(OrbitHeaderSubtitleKind.NONE, draft.subtitleKind)
        assertFalse(draft.allowsScrollDivider)
        assertFalse(draft.showsOverviewButton)

        val activeHealthy = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                agentTitle = "Header v2",
                activeCwd = "/Users/dev/orbit",
                hostName = "MacBook",
                hostCount = 1,
                isConnectionHealthy = true,
                gitBranch = "main",
            ),
        )
        assertEquals(OrbitHeaderMode.ACTIVE_SESSION, activeHealthy.mode)
        assertEquals(OrbitHeaderDegradedTone.NONE, activeHealthy.degradedTone)
        assertEquals(OrbitHeaderSubtitleKind.REPO_BRANCH, activeHealthy.subtitleKind)
        assertEquals("orbit", activeHealthy.subtitlePrimary)
        assertEquals("main", activeHealthy.subtitleSecondary)
        assertTrue(activeHealthy.showsTitleChevron)
        assertEquals(OrbitHeaderTitleAction.WORKSPACE_MENU, activeHealthy.titleAction)
        assertTrue(activeHealthy.showsOverviewButton)

        val tildeUnset = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                agentTitle = "Chat",
                activeCwd = "~",
                hostName = "DevBox",
                hostCount = 1,
                isConnectionHealthy = true,
            ),
        )
        assertTrue(tildeUnset.isCwdUnset)
        assertEquals(OrbitHeaderSubtitleKind.HOST_SELECT_PROJECT, tildeUnset.subtitleKind)
        assertEquals("DevBox", tildeUnset.subtitlePrimary)

        val offline = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                agentTitle = "Deploy",
                activeCwd = "/srv/app",
                hostName = "Prod",
                hostCount = 1,
                isConnectionHealthy = false,
                isConnecting = false,
            ),
        )
        assertEquals(OrbitHeaderSubtitleKind.OFFLINE, offline.subtitleKind)
        assertEquals(OrbitHeaderDegradedTone.DANGER, offline.degradedTone)
        assertEquals(OrbitHeaderTitleAction.RECONNECT, offline.titleAction)
        assertFalse(offline.showsTitleChevron)

        val subagent = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                agentTitle = "Auditor",
                parentAgentTitle = "Header v2",
                activeCwd = "/Users/dev/orbit",
                hostName = "MacBook",
                hostCount = 1,
                isConnectionHealthy = true,
            ),
        )
        assertEquals(OrbitHeaderMode.SUBAGENT, subagent.mode)
        assertTrue(subagent.showsLeadingBack)
        assertEquals(OrbitHeaderSubtitleKind.SUBAGENT_PARENT, subagent.subtitleKind)
        assertEquals("Header v2", subagent.subtitlePrimary)
        assertFalse(subagent.showsOverviewButton)

        val pa = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                isPersonalAgentSession = true,
                agentTitle = "Personal Router",
                activeCwd = "~",
                hostName = "MacBook",
                hostCount = 3,
                isConnectionHealthy = true,
            ),
        )
        assertEquals(OrbitHeaderMode.PERSONAL_AGENT, pa.mode)
        assertEquals(OrbitHeaderTitleKind.PERSONAL_AGENT, pa.titleKind)
        assertEquals(OrbitHeaderSubtitleKind.HOSTS_COUNT, pa.subtitleKind)
        assertTrue(pa.showsOverviewButton)
    }

    @Test
    fun stepDisplayModeResolutionDebounceAndStorageHelpersMatchCrossPlatformContract() {
        assertEquals(300L, STEP_GROUP_AUTO_COLLAPSE_DELAY_MS)

        // Default OrbitUiState values stay in sync
        val defaultState = OrbitUiState()
        assertEquals(FfiStepDisplayMode.EXPAND_ACTIVE, defaultState.stepDisplayMode)
        assertTrue(defaultState.coalesceExploration)

        // Storage parsing + legacy coalesce_exploration fallback
        assertEquals(FfiStepDisplayMode.EXPAND_ACTIVE, parseStepDisplayModeStorage(null, null))
        assertEquals(FfiStepDisplayMode.EXPAND_ACTIVE, parseStepDisplayModeStorage(null, true))
        assertEquals(FfiStepDisplayMode.ALWAYS_EXPANDED, parseStepDisplayModeStorage(null, false))
        assertEquals(FfiStepDisplayMode.ALWAYS_COLLAPSED, parseStepDisplayModeStorage("always_collapsed", false))
        assertEquals(FfiStepDisplayMode.EXPAND_ACTIVE, parseStepDisplayModeStorage(" EXPAND_ACTIVE ", false))
        assertEquals(FfiStepDisplayMode.ALWAYS_EXPANDED, parseStepDisplayModeStorage("always_expanded", true))
        assertEquals("always_collapsed", FfiStepDisplayMode.ALWAYS_COLLAPSED.toStorageSlug())
        assertEquals("expand_active", FfiStepDisplayMode.EXPAND_ACTIVE.toStorageSlug())
        assertEquals("always_expanded", FfiStepDisplayMode.ALWAYS_EXPANDED.toStorageSlug())

        // Derived coalesceExploration invariant & legacy setter delegation
        assertTrue(FfiStepDisplayMode.ALWAYS_COLLAPSED.toCoalesceExploration())
        assertTrue(FfiStepDisplayMode.EXPAND_ACTIVE.toCoalesceExploration())
        assertFalse(FfiStepDisplayMode.ALWAYS_EXPANDED.toCoalesceExploration())
        assertEquals(
            FfiStepDisplayMode.ALWAYS_EXPANDED,
            resolveCoalesceExplorationToggle(FfiStepDisplayMode.EXPAND_ACTIVE, enabled = false),
        )
        assertEquals(
            FfiStepDisplayMode.ALWAYS_EXPANDED,
            resolveCoalesceExplorationToggle(FfiStepDisplayMode.ALWAYS_COLLAPSED, enabled = false),
        )
        assertEquals(
            FfiStepDisplayMode.EXPAND_ACTIVE,
            resolveCoalesceExplorationToggle(FfiStepDisplayMode.ALWAYS_EXPANDED, enabled = true),
        )
        assertEquals(
            FfiStepDisplayMode.ALWAYS_COLLAPSED,
            resolveCoalesceExplorationToggle(FfiStepDisplayMode.ALWAYS_COLLAPSED, enabled = true),
        )
        assertEquals(
            FfiStepDisplayMode.EXPAND_ACTIVE,
            resolveCoalesceExplorationToggle(FfiStepDisplayMode.EXPAND_ACTIVE, enabled = true),
        )

        // isStepGroupAutoExpandCandidate requires EXPAND_ACTIVE + active + trailing latest
        assertTrue(isStepGroupAutoExpandCandidate(FfiStepDisplayMode.EXPAND_ACTIVE, isActive = true, isTrailingLatest = true))
        assertFalse(isStepGroupAutoExpandCandidate(FfiStepDisplayMode.EXPAND_ACTIVE, isActive = false, isTrailingLatest = true))
        assertFalse(isStepGroupAutoExpandCandidate(FfiStepDisplayMode.EXPAND_ACTIVE, isActive = true, isTrailingLatest = false))
        assertFalse(isStepGroupAutoExpandCandidate(FfiStepDisplayMode.ALWAYS_COLLAPSED, isActive = true, isTrailingLatest = true))
        assertFalse(isStepGroupAutoExpandCandidate(FfiStepDisplayMode.ALWAYS_EXPANDED, isActive = true, isTrailingLatest = true))

        // resolveStepGroupEffectiveExpanded across all 3 modes + manual overrides + errors + debounce hold
        for (mode in FfiStepDisplayMode.entries) {
            assertTrue(
                resolveStepGroupEffectiveExpanded(
                    userExpandState = 1,
                    autoOpenForError = false,
                    stepDisplayMode = mode,
                    isAutoExpandCandidate = false,
                    holdingAutoCollapse = false,
                ),
            )
            assertFalse(
                resolveStepGroupEffectiveExpanded(
                    userExpandState = -1,
                    autoOpenForError = true,
                    stepDisplayMode = mode,
                    isAutoExpandCandidate = true,
                    holdingAutoCollapse = true,
                ),
            )
        }
        // ALWAYS_COLLAPSED
        assertFalse(
            resolveStepGroupEffectiveExpanded(
                userExpandState = 0,
                autoOpenForError = false,
                stepDisplayMode = FfiStepDisplayMode.ALWAYS_COLLAPSED,
                isAutoExpandCandidate = true,
                holdingAutoCollapse = true,
            ),
        )
        assertTrue(
            resolveStepGroupEffectiveExpanded(
                userExpandState = 0,
                autoOpenForError = true,
                stepDisplayMode = FfiStepDisplayMode.ALWAYS_COLLAPSED,
            ),
        )
        // EXPAND_ACTIVE
        assertFalse(
            resolveStepGroupEffectiveExpanded(
                userExpandState = 0,
                autoOpenForError = false,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                isAutoExpandCandidate = false,
                holdingAutoCollapse = false,
            ),
        )
        assertTrue(
            resolveStepGroupEffectiveExpanded(
                userExpandState = 0,
                autoOpenForError = false,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                isAutoExpandCandidate = true,
                holdingAutoCollapse = false,
            ),
        )
        assertTrue(
            resolveStepGroupEffectiveExpanded(
                userExpandState = 0,
                autoOpenForError = false,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                isAutoExpandCandidate = false,
                holdingAutoCollapse = true,
            ),
        )
        assertTrue(
            resolveStepGroupEffectiveExpanded(
                userExpandState = 0,
                autoOpenForError = true,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                isAutoExpandCandidate = false,
                holdingAutoCollapse = false,
            ),
        )
        // ALWAYS_EXPANDED
        assertTrue(
            resolveStepGroupEffectiveExpanded(
                userExpandState = 0,
                autoOpenForError = false,
                stepDisplayMode = FfiStepDisplayMode.ALWAYS_EXPANDED,
                isAutoExpandCandidate = false,
                holdingAutoCollapse = false,
            ),
        )

        // 300ms hold transition guard: zero flash on initial mount, synchronous hold on true -> false, instant clear on override/mode change
        assertFalse(
            computeStepGroupAutoCollapseHold(
                prevCandidate = false,
                prevMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                wasHolding = false,
                isAutoExpandCandidate = false,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                userExpandState = 0,
                autoOpenForError = false,
            ),
        )
        assertTrue(
            computeStepGroupAutoCollapseHold(
                prevCandidate = true,
                prevMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                wasHolding = false,
                isAutoExpandCandidate = false,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                userExpandState = 0,
                autoOpenForError = false,
            ),
        )
        assertTrue(
            computeStepGroupAutoCollapseHold(
                prevCandidate = false,
                prevMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                wasHolding = true,
                isAutoExpandCandidate = false,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                userExpandState = 0,
                autoOpenForError = false,
            ),
        )
        // Re-activating within 300ms cancels hold immediately
        assertFalse(
            computeStepGroupAutoCollapseHold(
                prevCandidate = false,
                prevMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                wasHolding = true,
                isAutoExpandCandidate = true,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                userExpandState = 0,
                autoOpenForError = false,
            ),
        )
        // Manual collapse or error clears hold immediately
        assertFalse(
            computeStepGroupAutoCollapseHold(
                prevCandidate = true,
                prevMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                wasHolding = true,
                isAutoExpandCandidate = false,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                userExpandState = -1,
                autoOpenForError = false,
            ),
        )
        assertFalse(
            computeStepGroupAutoCollapseHold(
                prevCandidate = true,
                prevMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                wasHolding = true,
                isAutoExpandCandidate = false,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                userExpandState = 0,
                autoOpenForError = true,
            ),
        )
        // Switching mode in Settings clears or skips hold immediately (no 300ms delay)
        assertFalse(
            computeStepGroupAutoCollapseHold(
                prevCandidate = true,
                prevMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                wasHolding = true,
                isAutoExpandCandidate = false,
                stepDisplayMode = FfiStepDisplayMode.ALWAYS_COLLAPSED,
                userExpandState = 0,
                autoOpenForError = false,
            ),
        )
        assertFalse(
            computeStepGroupAutoCollapseHold(
                prevCandidate = true,
                prevMode = FfiStepDisplayMode.ALWAYS_EXPANDED,
                wasHolding = false,
                isAutoExpandCandidate = false,
                stepDisplayMode = FfiStepDisplayMode.EXPAND_ACTIVE,
                userExpandState = 0,
                autoOpenForError = false,
            ),
        )

        // Trilingual Settings search finds Step display under Appearance with focusKey = "step_display"
        for (query in listOf("step display", "步骤展示方式", "ステップの表示")) {
            val hits = searchOrbitSettings(query)
            assertTrue(
                "Expected step_display hit for query '$query'",
                hits.any {
                    it.entry.destination == SettingsDestination.APPEARANCE &&
                        it.entry.focusKey == "step_display"
                },
            )
        }
    }

    @Test
    fun projectTurnsSetsIsTrailingLatestOnlyForLastUnfollowedStepGroupInLatestTurn() {
        val counts = FfiTurnWorkCounts(
            editedFileCount = 0u,
            createdFileCount = 0u,
            commandCount = 0u,
            readFileCount = 0u,
            searchCount = 0u,
            subagentCount = 0u,
            mcpServerCount = 0u,
            otherToolCount = 0u,
            thoughtCount = 2u,
            narrationCount = 0u,
            actionSteps = 0u,
            totalSteps = 2u,
            failedCount = 0u,
            deniedCount = 0u,
            unrecoveredFailureCount = 0u,
            additions = 0u,
            deletions = 0u,
        )
        val summary = FfiWorkSummaryResult(
            counts = counts,
            label = "2 steps",
            liveLabel = "Working",
            liveDetail = null,
            labelIncludesFailure = false,
        )
        fun twoThoughts(prefix: String, baseSeq: ULong): List<FfiTimelineItem> = listOf(
            FfiTimelineItem.AssistantThinking(
                seq = baseSeq,
                itemId = "$prefix-1",
                text = "a",
                headline = "Think 1",
                timestampMs = null,
            ),
            FfiTimelineItem.AssistantThinking(
                seq = baseSeq + 1uL,
                itemId = "$prefix-2",
                text = "b",
                headline = "Think 2",
                timestampMs = null,
            ),
        )
        fun makeGroup(
            key: String,
            seq: ULong,
            hasFollowingContent: Boolean = false,
            hasRunningStep: Boolean = false,
        ) = FfiTurnLiveSegment.StepGroup(
            key = key,
            firstSeq = seq,
            items = twoThoughts(key, seq),
            summary = summary,
            thoughtDurationMs = null,
            workDurationMs = null,
            startedAtMs = null,
            latestActivityMs = null,
            hasFollowingContent = hasFollowingContent,
            hasRunningStep = hasRunningStep,
            workOrdinal = 1u,
            foldHint = null,
        )
        fun makeTurn(
            key: String,
            turnIndex: UInt,
            anchorSeq: ULong,
            segments: List<FfiTurnLiveSegment>,
            hasActiveItem: Boolean = false,
        ) = FfiStageTurn(
            key = key,
            turnIndex = turnIndex,
            anchorSeq = anchorSeq,
            userPrompt = null,
            agentMessage = null,
            isCompactionCommand = false,
            foldedSteps = emptyList(),
            workCounts = counts,
            workSummaryLabel = "2 steps",
            workSummaryLiveLabel = "Working",
            workSummaryLiveDetail = null,
            workSummaryIncludesFailure = false,
            thoughtDurationMs = null,
            workDurationMs = null,
            turnDurationMs = null,
            terminalReply = null,
            lastAssistantReply = null,
            notices = emptyList(),
            compactions = emptyList(),
            liveSegments = segments,
            turnDiffs = emptyList(),
            hasError = false,
            hasUnrecoveredError = false,
            hasActiveItem = hasActiveItem,
            startedAtMs = null,
            completedAtMs = null,
            latestActivityMs = null,
            latestVisibleProgressMs = null,
            hasVisibleBody = true,
        )

        // 1. Single active trailing step group in the latest turn -> isTrailingLatest = true
        val olderTurn = makeTurn("turn-0", 0u, 1uL, listOf(makeGroup("old", 1uL)))
        val trailingActiveTurn = makeTurn(
            key = "turn-1",
            turnIndex = 1u,
            anchorSeq = 10uL,
            segments = listOf(makeGroup("cur", 10uL, hasFollowingContent = false, hasRunningStep = true)),
            hasActiveItem = true,
        )
        val trailingGroups = projectTurnsToStageRows(
            turns = listOf(olderTurn, trailingActiveTurn),
            activeTurnKey = "turn-1",
            isAgentBusy = true,
        ).filterIsInstance<StageDisplayRow.StepGroup>()
        assertEquals(2, trailingGroups.size)
        assertFalse(trailingGroups[0].isTrailingLatest)
        assertFalse(trailingGroups[0].isActive)
        assertTrue(trailingGroups[1].isTrailingLatest)
        assertTrue(trailingGroups[1].isActive)

        // 2. Followed by assistant prose -> isTrailingLatest = false
        val reply = FfiTimelineItem.AssistantMessage(
            seq = 15uL,
            itemId = "reply-1",
            text = "Here is the answer.",
            streaming = true,
            blocks = emptyList(),
            timestampMs = null,
        )
        val withProseTurn = makeTurn(
            key = "turn-1",
            turnIndex = 1u,
            anchorSeq = 10uL,
            segments = listOf(
                makeGroup("cur", 10uL, hasFollowingContent = false, hasRunningStep = false),
                FfiTurnLiveSegment.AssistantMessage(key = "msg-1", item = reply),
            ),
            hasActiveItem = true,
        )
        val proseGroups = projectTurnsToStageRows(
            turns = listOf(withProseTurn),
            activeTurnKey = "turn-1",
            isAgentBusy = true,
        ).filterIsInstance<StageDisplayRow.StepGroup>()
        assertEquals(1, proseGroups.size)
        assertFalse(proseGroups[0].isTrailingLatest)

        // 3. Followed by a second step group -> first is false, second is true
        val twoGroupsTurn = makeTurn(
            key = "turn-1",
            turnIndex = 1u,
            anchorSeq = 10uL,
            segments = listOf(
                makeGroup("g1", 10uL, hasFollowingContent = false, hasRunningStep = false),
                makeGroup("g2", 20uL, hasFollowingContent = false, hasRunningStep = true),
            ),
            hasActiveItem = true,
        )
        val twoGroups = projectTurnsToStageRows(
            turns = listOf(twoGroupsTurn),
            activeTurnKey = "turn-1",
            isAgentBusy = true,
        ).filterIsInstance<StageDisplayRow.StepGroup>()
        assertEquals(2, twoGroups.size)
        assertFalse(twoGroups[0].isTrailingLatest)
        assertFalse(twoGroups[0].isActive)
        assertTrue(twoGroups[1].isTrailingLatest)
        assertTrue(twoGroups[1].isActive)

        // 4. Followed by a Notice or flagged hasFollowingContent = true -> isTrailingLatest = false
        val notice = FfiTimelineItem.Notice(
            seq = 25uL,
            level = "info",
            message = "Paused",
            retry = null,
            timestampMs = null,
        )
        val withNoticeTurn = makeTurn(
            key = "turn-1",
            turnIndex = 1u,
            anchorSeq = 10uL,
            segments = listOf(
                makeGroup("g1", 10uL, hasFollowingContent = false, hasRunningStep = false),
                FfiTurnLiveSegment.Notice(key = "n-1", item = notice),
            ),
            hasActiveItem = true,
        )
        val noticeGroups = projectTurnsToStageRows(
            turns = listOf(withNoticeTurn),
            activeTurnKey = "turn-1",
            isAgentBusy = true,
        ).filterIsInstance<StageDisplayRow.StepGroup>()
        assertEquals(1, noticeGroups.size)
        assertFalse(noticeGroups[0].isTrailingLatest)

        val flaggedFollowingTurn = makeTurn(
            key = "turn-1",
            turnIndex = 1u,
            anchorSeq = 10uL,
            segments = listOf(makeGroup("g1", 10uL, hasFollowingContent = true, hasRunningStep = true)),
            hasActiveItem = true,
        )
        val flaggedGroups = projectTurnsToStageRows(
            turns = listOf(flaggedFollowingTurn),
            activeTurnKey = "turn-1",
            isAgentBusy = true,
        ).filterIsInstance<StageDisplayRow.StepGroup>()
        assertEquals(1, flaggedGroups.size)
        assertFalse(flaggedGroups[0].isTrailingLatest)
        assertFalse(flaggedGroups[0].isActive)
    }

    @Test
    fun cleanDelegatedDirectiveTextUnwrapsOrbitSystemAndHidesNoise() {
        assertEquals("", cleanDelegatedDirectiveText(""))
        assertEquals("", cleanDelegatedDirectiveText("   \n\n  "))

        val wrapped = """
            <orbit-system version="1" kind="agent-message" source-agent-id="ag_router">
            Investigate &lt;Trace&gt; icon &amp; alignment.
            </orbit-system>
        """.trimIndent()
        assertEquals("Investigate <Trace> icon & alignment.", cleanDelegatedDirectiveText(wrapped))

        val withFleetDelta = """
            <orbit-system version="1" kind="agent-message" source-agent-id="ag_router">
            &lt;orbit-fleet-delta rev=&quot;3&quot;&gt;
            - worker1
            &lt;/orbit-fleet-delta&gt;

            Ship Scheme B.
            </orbit-system>
        """.trimIndent()
        assertEquals("Ship Scheme B.", cleanDelegatedDirectiveText(withFleetDelta))

        val pureFleetNoise = """
            <orbit-system version="1" kind="agent-message">
            &lt;orbit-fleet-state rev=&quot;1&quot;&gt;ok&lt;/orbit-fleet-state&gt;
            </orbit-system>
        """.trimIndent()
        assertEquals("", cleanDelegatedDirectiveText(pureFleetNoise))

        val notificationNoise = """
            <orbit-system version="1" kind="agent-notification" event="finished">
            Agent finished.
            </orbit-system>
        """.trimIndent()
        assertEquals("", cleanDelegatedDirectiveText(notificationNoise))

        val heartbeatNoise = """
            <orbit-system version="1" kind="heartbeat">
            Check timers.
            </orbit-system>
        """.trimIndent()
        assertEquals("", cleanDelegatedDirectiveText(heartbeatNoise))

        // Regular prose mentioning `<orbit-system>` inline must remain intact.
        val prose = "Keep stripping `<orbit-system>` wrapper tags when unwrapping."
        assertEquals(prose, cleanDelegatedDirectiveText(prose))
    }

    @Test
    fun shouldRenderUserPromptAsDelegatedDirectiveFollowsSchemeB() {
        // Provider-native subagent: every turn renders with top-right provenance
        assertTrue(
            shouldRenderUserPromptAsDelegatedDirective(
                isProviderSubagent = true,
                turnIndex = 0u,
                hasBadges = false,
                parentAgentId = "parent-1",
            )
        )
        assertTrue(
            shouldRenderUserPromptAsDelegatedDirective(
                isProviderSubagent = true,
                turnIndex = 3u,
                hasBadges = true,
                parentAgentId = null,
            )
        )
        // Managed child subagent: only opening legacy turn 0 with no badges
        assertTrue(
            shouldRenderUserPromptAsDelegatedDirective(
                isProviderSubagent = false,
                turnIndex = 0u,
                hasBadges = false,
                parentAgentId = "parent-1",
            )
        )
        assertFalse(
            shouldRenderUserPromptAsDelegatedDirective(
                isProviderSubagent = false,
                turnIndex = 0u,
                hasBadges = true,
                parentAgentId = "parent-1",
            )
        )
        assertFalse(
            shouldRenderUserPromptAsDelegatedDirective(
                isProviderSubagent = false,
                turnIndex = 1u,
                hasBadges = false,
                parentAgentId = "parent-1",
            )
        )
        assertFalse(
            shouldRenderUserPromptAsDelegatedDirective(
                isProviderSubagent = false,
                turnIndex = 0u,
                hasBadges = false,
                parentAgentId = "   ",
            )
        )
        // Root session: always stays plain UserPromptBubble without provenance
        assertFalse(
            shouldRenderUserPromptAsDelegatedDirective(
                isProviderSubagent = false,
                turnIndex = 0u,
                hasBadges = false,
                parentAgentId = null,
            )
        )
    }

    @Test
    fun isAgentMessageDelegatedBubbleKeepsPermissionCardsInline() {
        val base = FfiTimelineItem.AgentMessage(
            seq = 1uL,
            messageId = "am-1",
            kind = FfiAgentMessageKind.DIRECT_MESSAGE,
            sourceAgentId = "parent-1",
            sourceHostId = "host-1",
            sourceTitle = "Personal Agent",
            event = null,
            displaySourceAgentId = "parent-1",
            displaySourceHostId = "host-1",
            displaySourceTitle = "Personal Agent",
            displayEvent = null,
            text = "Please inspect.",
            permissionContext = null,
            deliveryStatus = FfiAgentMessageDeliveryStatus.DISPATCHED,
            deliveryTurnId = null,
            blockingTurnId = null,
            queuedAtMs = null,
            dispatchedAtMs = null,
            settledAtMs = null,
            visibility = FfiAgentMessageVisibility.DIRECT_PROMPT_BUBBLE,
            cleanText = "Please inspect.",
            blocks = emptyList(),
            timestampMs = null,
        )
        assertTrue(isAgentMessageDelegatedBubble(base))
        val inlineApproval = base.copy(
            visibility = FfiAgentMessageVisibility.INLINE_CARD,
            permissionContext = FfiPermissionCheckpointRef(
                childAgentId = "child-1",
                childHostId = "host-1",
                permissionRequestId = "req-1",
                title = "Run tests",
                allowedDecisions = listOf("allow", "deny"),
            ),
        )
        assertFalse(isAgentMessageDelegatedBubble(inlineApproval))
    }

    @Test
    fun visibleAgentMessageDeliveryStatusHidesRoutineStates() {
        assertNull(visibleAgentMessageDeliveryStatus(null))
        assertNull(visibleAgentMessageDeliveryStatus(FfiAgentMessageDeliveryStatus.DISPATCHED))
        assertNull(visibleAgentMessageDeliveryStatus(FfiAgentMessageDeliveryStatus.SETTLED))
        assertEquals(
            FfiAgentMessageDeliveryStatus.QUEUED,
            visibleAgentMessageDeliveryStatus(FfiAgentMessageDeliveryStatus.QUEUED),
        )
        assertEquals(
            FfiAgentMessageDeliveryStatus.DROPPED,
            visibleAgentMessageDeliveryStatus(FfiAgentMessageDeliveryStatus.DROPPED),
        )
    }

    @Test
    fun workspaceConflictResolutionAndWindowsPathNormalization() {
        assertEquals("C:/Repo/src/lib.rs", OrbitFormatters.normalizeConflictFilePath("\\\\?\\C:\\Repo\\src\\lib.rs"))
        assertEquals("//server/share/repo", OrbitFormatters.normalizeConflictFilePath("\\\\?\\UNC\\server\\share\\repo\\"))
        assertEquals("src/lib.rs", OrbitFormatters.shortFileLabel("\\\\?\\C:\\Repo\\src\\lib.rs", "c:/repo"))
        assertEquals("src/main.rs", OrbitFormatters.conflictFilePathKey(".\\src\\main.rs"))
        assertEquals("c:/repo/src/main.rs", OrbitFormatters.conflictFilePathKey("\\\\?\\C:\\Repo\\SRC\\Main.rs"))

        val t0 = "2026-12-10T10:00:00Z"
        val tOld = "2026-12-10T09:00:00Z"
        val nowMs = java.time.Instant.parse("2026-12-10T10:15:00Z").toEpochMilli()

        fun ev(seq: ULong, kind: FfiWorkspaceEventKind, filePath: String?, ts: String = t0) = FfiWorkspaceEvent(
            seq = seq,
            workspaceId = "ws_1",
            agentId = "ag_1",
            agentHandle = "peer",
            kind = kind,
            summary = "event $seq",
            filePath = filePath,
            createdAtRfc3339 = ts,
        )

        val events = listOf(
            ev(1uL, FfiWorkspaceEventKind.CONFLICT_WARNING, "src\\a.rs"),
            ev(2uL, FfiWorkspaceEventKind.CONFLICT_WARNING, "src/b.rs"),
            ev(3uL, FfiWorkspaceEventKind.CONFLICT_RESOLVED, "./src/a.rs"),
        )
        val afterSingleResolve = activeWorkspaceConflicts(events, nowMs = nowMs, allPeersIdle = false)
        assertEquals(listOf(2uL), afterSingleResolve.map { it.seq })

        val afterRewarn = events + ev(4uL, FfiWorkspaceEventKind.CONFLICT_WARNING, "src/a.rs")
        assertEquals(listOf(4uL, 2uL), activeWorkspaceConflicts(afterRewarn, nowMs = nowMs, allPeersIdle = false).map { it.seq })

        val globalResolved = listOf(
            ev(5uL, FfiWorkspaceEventKind.CONFLICT_RESOLVED, null),
            ev(2uL, FfiWorkspaceEventKind.CONFLICT_WARNING, "src/b.rs"),
        )
        assertTrue(activeWorkspaceConflicts(globalResolved, nowMs = nowMs, allPeersIdle = false).isEmpty())

        val stale = listOf(ev(1uL, FfiWorkspaceEventKind.CONFLICT_WARNING, "src/old.rs", tOld))
        assertEquals(listOf(1uL), activeWorkspaceConflicts(stale, nowMs = nowMs, allPeersIdle = false).map { it.seq })
        assertTrue(activeWorkspaceConflicts(stale, nowMs = nowMs, allPeersIdle = true).isEmpty())
    }

    @Test
    fun usageQuotasProjectionOrdersMultiAccountsDeterministicallyAndFiltersNoise() {
        val quotas = listOf(
            FfiProviderQuota(
                provider = FfiProviderKind.CLAUDE_CODE,
                providerLabel = "Claude Code",
                status = FfiQuotaProbeStatus.UNAUTHENTICATED,
                accountSlotId = null,
                accountLabel = null,
                windows = emptyList(),
                creditsRemaining = null,
                error = "Claude OAuth credentials not found",
            ),
            FfiProviderQuota(
                provider = FfiProviderKind.CODEX,
                providerLabel = "Codex",
                status = FfiQuotaProbeStatus.UNSUPPORTED_AUTH,
                accountSlotId = null,
                accountLabel = null,
                windows = emptyList(),
                creditsRemaining = null,
                error = "Codex using API key (no subscription quota)",
            ),
            FfiProviderQuota(
                provider = FfiProviderKind.CODEX,
                providerLabel = "Codex",
                status = FfiQuotaProbeStatus.READY,
                accountSlotId = "slot_10",
                accountLabel = "ten@example.com",
                windows = listOf(FfiQuotaWindow("Codex · Weekly Window", 5f, null, false)),
                creditsRemaining = null,
                error = null,
            ),
            FfiProviderQuota(
                provider = FfiProviderKind.ANTIGRAVITY,
                providerLabel = "Antigravity",
                status = FfiQuotaProbeStatus.READY,
                accountSlotId = "slot_2",
                accountLabel = "two@gmail.com",
                windows = listOf(
                    FfiQuotaWindow("Claude and GPT models · Weekly Limit Remaining", 15f, null, false),
                    FfiQuotaWindow("Gemini Models · Five Hour Limit Remaining", 80f, null, false),
                    FfiQuotaWindow("Gemini Models · Unknown Window", 0f, null, true),
                ),
                creditsRemaining = null,
                error = null,
            ),
            FfiProviderQuota(
                provider = FfiProviderKind.ANTIGRAVITY,
                providerLabel = "Antigravity",
                status = FfiQuotaProbeStatus.READY,
                accountSlotId = null,
                accountLabel = "main@gmail.com",
                windows = listOf(FfiQuotaWindow("Gemini Models · Five Hour Limit Remaining", 10f, null, false)),
                creditsRemaining = null,
                error = null,
            ),
            FfiProviderQuota(
                provider = FfiProviderKind.CODEX,
                providerLabel = "Codex",
                status = FfiQuotaProbeStatus.READY,
                accountSlotId = "slot_2",
                accountLabel = "two@example.com",
                windows = listOf(FfiQuotaWindow("Codex · 5-Hour Window", 92f, null, false)),
                creditsRemaining = null,
                error = null,
            ),
            FfiProviderQuota(
                provider = FfiProviderKind.CLAUDE_CODE,
                providerLabel = "Claude Code",
                status = FfiQuotaProbeStatus.ERROR,
                accountSlotId = "slot_1",
                accountLabel = "work@anthropic.com",
                windows = emptyList(),
                creditsRemaining = null,
                error = "HTTP 401 Unauthorized",
            ),
        )
        val forecasts = listOf(
            FfiQuotaDepletionForecast(
                provider = "codex",
                accountSlotId = "slot_2",
                windowLabel = "Codex · 5-Hour Window",
                remainingPercent = 8.0,
                burnRatePctPerHour = 12.0,
                estimatedDepletionSecs = 2400uL,
                resetsInSecs = 7200uL,
                likelyToExhaustBeforeReset = true,
            ),
        )

        val projected = projectMobileQuotas(quotas, forecasts)
        assertEquals(2, projected.inactiveCount)
        assertEquals(1, projected.errors.size)
        assertEquals(MobileQuotaErrorCategory.AUTH_EXPIRED, projected.errors[0].errorCategory)
        assertFalse(projected.errors[0].showSlotBadge)

        assertEquals(
            listOf(
                "pq::antigravity::default",
                "pq::antigravity::slot_2",
                "pq::codex::slot_2",
                "pq::codex::slot_10",
            ),
            projected.active.map { it.key },
        )
        assertTrue(projected.active[0].showSlotBadge)
        assertTrue(projected.active[0].isDefaultSlot)
        assertTrue(projected.active[1].showSlotBadge)
        assertFalse(projected.active[1].isDefaultSlot)
        assertEquals(listOf("Gemini Models", "Claude & GPT Models"), projected.active[1].windowGroups.map { it.groupHeading })
        assertTrue(projected.active[1].windowGroups[0].windows[1].isUnknown)

        val codexWin = projected.active[2].windowGroups[0].windows[0]
        assertEquals(MobileQuotaWindowKind.FIVE_HOUR, codexWin.kind)
        assertEquals("40m", codexWin.paceDurationText)
        assertTrue(codexWin.paceLikelyExhaust)

        val snap = FfiUsageInsightsSnapshot(
            days = 7u,
            totalCostUsd = 12.5,
            totalCacheSavingsUsd = 0.0,
            totalInputTokens = 100_000uL,
            totalOutputTokens = 25_000uL,
            totalCacheReadTokens = 0uL,
            totalCacheWriteTokens = 0uL,
            totalTurns = 10u,
            daily = listOf(
                FfiUsageDailyPoint("2026-12-12", 50_000uL, 10_000uL, 0uL, 0uL, 5.0, 4u),
                FfiUsageDailyPoint("2026-12-13", 50_000uL, 15_000uL, 0uL, 0uL, 7.5, 6u),
            ),
            byModel = listOf(
                FfiUsageModelBreakdown("claude_code", "claude-opus-4-6", 80_000uL, 20_000uL, 0uL, 0uL, 10.0, 8u),
                FfiUsageModelBreakdown("codex", "gpt-5.4", 20_000uL, 5_000uL, 0uL, 0uL, 2.5, 2u),
            ),
            byProject = listOf(
                FfiUsageProjectBreakdown("/Users/dev/Code/orbit", 12.5, 125_000uL, 10u),
            ),
            forecasts = forecasts,
        )
        val overview = buildMobileSpendOverview(snap, 7)
        assertNotNull(overview)
        assertEquals("$12.50", overview!!.totalCostText)
        assertEquals("$6.25", overview.perActiveDayText)
        assertNull(overview.cacheSavingsText)
        assertEquals("125.0k", overview.totalTokensCompact)

        val byProv = buildMobileBreakdownRows(
            snap = snap,
            view = MobileUsageBreakdownKind.PROVIDER,
            formatProviderName = { if (it == "claude_code") "Claude Code" else "Codex" },
            basenameOfPath = { it.substringAfterLast('/') },
        )
        assertEquals(listOf("Claude Code", "Codex"), byProv.map { it.label })
        assertEquals(listOf("80%", "20%"), byProv.map { it.shareText })
    }
}
