package dev.orbit.android

import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.resolveScopedHostCwd
import dev.orbit.android.ui.composer.COMPOSER_LONG_PRESS_DURATION_MS
import dev.orbit.android.ui.composer.modelSupportsFastMode
import dev.orbit.android.ui.sheets.SettingsDestination
import dev.orbit.android.ui.sheets.matchesGitDiscardConfirmation
import dev.orbit.android.ui.sheets.searchOrbitSettings
import dev.orbit.android.ui.shell.OrbitHeaderDegradedTone
import dev.orbit.android.ui.shell.OrbitHeaderDisplayInput
import dev.orbit.android.ui.shell.OrbitHeaderMode
import dev.orbit.android.ui.shell.OrbitHeaderSubtitleKind
import dev.orbit.android.ui.shell.OrbitHeaderTitleAction
import dev.orbit.android.ui.shell.OrbitHeaderTitleKind
import dev.orbit.android.ui.shell.resolveOrbitHeaderDisplayModel
import dev.orbit.android.ui.stage.StageDisplayRow
import dev.orbit.android.ui.stage.StageLinkTargetKind
import dev.orbit.android.ui.stage.computeOlderPrefetchThresholdRows
import dev.orbit.android.ui.stage.hasProviderSubagentTurnContent
import dev.orbit.android.ui.stage.isHiddenWakeupLabel
import dev.orbit.android.ui.stage.isProjectedProviderSubagentPromptOnly
import dev.orbit.android.ui.stage.parseStageLinkTarget
import dev.orbit.android.ui.stage.projectTurnsToStageRows
import dev.orbit.android.ui.stage.resolveManagedChildSubagents
import dev.orbit.android.ui.stage.resolveSessionSubagents
import dev.orbit.android.ui.stage.resolveStageFileLinkPath
import dev.orbit.android.ui.stage.resolveStepFoldSlice
import dev.orbit.android.ui.stage.sanitizedProviderFallbackPrompt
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
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiHostCard
import uniffi.orbit_ffi_uniffi.FfiHostDetail
import uniffi.orbit_ffi_uniffi.FfiHostRouteMode
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiProviderModelSpec
import uniffi.orbit_ffi_uniffi.FfiProviderSubagentDescriptor
import uniffi.orbit_ffi_uniffi.FfiProviderSubagentStatus
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiStageTurn
import uniffi.orbit_ffi_uniffi.FfiTimelineItem
import uniffi.orbit_ffi_uniffi.FfiToolStatus
import uniffi.orbit_ffi_uniffi.FfiTurnLiveSegment
import uniffi.orbit_ffi_uniffi.FfiTurnWorkCounts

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
        assertTrue(rows.any { it is StageDisplayRow.Prompt })
        assertTrue(rows.any { it is StageDisplayRow.MarkdownBlock })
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
}
