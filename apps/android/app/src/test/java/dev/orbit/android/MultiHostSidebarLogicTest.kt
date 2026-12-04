package dev.orbit.android

import dev.orbit.android.store.ComposerDraftState
import dev.orbit.android.store.OrbitUiState
import dev.orbit.android.store.QuotedDiffSnippet
import dev.orbit.android.store.ScopedComposerExtras
import dev.orbit.android.store.StagedAttachmentItem
import dev.orbit.android.store.applyScopedComposerTransition
import dev.orbit.android.store.applyStagedAttachmentCompletionAtomic
import dev.orbit.android.store.buildComposerScopeKey
import dev.orbit.android.store.extractScopedExtras
import dev.orbit.android.store.scheduleRunsCacheKey
import dev.orbit.android.store.transitionScopedComposerInState
import dev.orbit.android.ui.shell.computeFleetHealthSummary
import dev.orbit.android.ui.shell.isSidebarConversationSelected
import dev.orbit.android.ui.shell.isSidebarProjectActive
import dev.orbit.android.ui.shell.projectMultiHostSidebar
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.orbit_ffi_uniffi.FfiAgentCard
import uniffi.orbit_ffi_uniffi.FfiConnectionState
import uniffi.orbit_ffi_uniffi.FfiFleetSidebar
import uniffi.orbit_ffi_uniffi.FfiHostCard
import uniffi.orbit_ffi_uniffi.FfiHostDetail
import uniffi.orbit_ffi_uniffi.FfiHostRouteMode
import uniffi.orbit_ffi_uniffi.FfiProviderKind
import uniffi.orbit_ffi_uniffi.FfiSessionMode
import uniffi.orbit_ffi_uniffi.FfiSidebarConversation
import uniffi.orbit_ffi_uniffi.FfiSidebarProjectGroup
import uniffi.orbit_ffi_uniffi.FfiSidebarProjectSort
import uniffi.orbit_ffi_uniffi.FfiSidebarThreadFilter

class MultiHostSidebarLogicTest {

    private fun hostCard(
        id: String,
        name: String,
        state: FfiConnectionState = FfiConnectionState.ONLINE_DIRECT,
    ): FfiHostCard = FfiHostCard(
        hostId = id,
        displayName = name,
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
        connectionState = state,
        lastError = null,
        availableProviders = emptyList(),
        workspaceCount = 0u,
        agentCount = 0u,
        pendingApprovalCount = 0u,
        supportsServerQueue = false,
        isLocal = false,
        meshParticipate = true,
    )

    private fun agentCard(
        id: String,
        cwd: String = "/repo/orbit",
        title: String = "Session $id",
        archivedAt: String? = null,
        updatedAt: String = "2026-12-04T10:00:00Z",
    ): FfiAgentCard = FfiAgentCard(
        agentId = id,
        workspaceId = "ws_1",
        cwd = cwd,
        title = title,
        provider = FfiProviderKind.CLAUDE_CODE,
        providerLabel = "Claude Code",
        model = null,
        effort = null,
        fastMode = false,
        mode = FfiSessionMode.Default,
        statusLabel = "idle",
        isRunning = false,
        hasBackgroundTasks = false,
        hasArmedTimers = false,
        hasRunningSubagents = false,
        hasPendingAsyncWork = false,
        isAwaitingPermission = false,
        parentAgentId = null,
        parentHostId = null,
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
        createdAtRfc3339 = updatedAt,
        lastHumanPromptAtRfc3339 = updatedAt,
        updatedAtRfc3339 = updatedAt,
        isPinned = false,
        seenSeq = 1u,
        isUnread = false,
        queuedPrompts = emptyList(),
        labels = emptyMap(),
        isPersonalRouter = false,
    )

    private fun hostDetail(
        host: FfiHostCard,
        revision: ULong = 1u,
        archived: List<FfiAgentCard> = emptyList(),
    ): FfiHostDetail = FfiHostDetail(
        revision = revision,
        host = host,
        discoveredProjects = emptyList(),
        directoryListing = null,
        providerCatalogs = emptyList(),
        workspaces = emptyList(),
        agents = emptyList(),
        archivedAgents = archived,
        lastCreatedAgentId = null,
        replacedOptimisticAgents = emptyMap(),
        quotas = emptyList(),
        terminals = emptyList(),
        activeTerminalId = null,
        activeTerminalSlot = 0u,
        schedules = emptyList(),
        providerSubagents = emptyMap(),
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

    private fun sidebarConversation(
        hostId: String,
        agentId: String,
        isPinned: Boolean = false,
    ): FfiSidebarConversation = FfiSidebarConversation(
        hostId = hostId,
        agent = agentCard(agentId),
        isWorktree = false,
        isPinned = isPinned,
        isUnread = false,
        seenSeq = 1u,
    )

    private fun projectGroup(
        id: String,
        hostId: String,
        name: String,
        isHome: Boolean = false,
        conversations: List<FfiSidebarConversation> = emptyList(),
    ): FfiSidebarProjectGroup = FfiSidebarProjectGroup(
        id = id,
        hostId = hostId,
        name = name,
        primaryCwd = if (isHome) "~" else "/code/$name",
        directories = listOf(if (isHome) "~" else "/code/$name"),
        gitBranch = "main",
        isGitRepo = !isHome,
        nestedGitRepos = emptyList(),
        pinnedProjectId = null,
        isHomeWorkspace = isHome,
        sortWeightMs = 1L,
        sortOrderKey = name,
        conversations = conversations,
        workspaces = emptyList(),
        unclassifiedConversations = emptyList(),
    )

    @Test
    fun fleetHealthSummaryShowsPillOnlyWhenMultiHostOrDegraded() {
        val empty = computeFleetHealthSummary(emptyList())
        assertEquals(0, empty.total)
        assertFalse(empty.shouldShowPill)

        val singleOnline = computeFleetHealthSummary(listOf(hostCard("h1", "Mac", FfiConnectionState.ONLINE_DIRECT)))
        assertEquals(1, singleOnline.online)
        assertFalse(singleOnline.shouldShowPill)

        val singleOffline = computeFleetHealthSummary(listOf(hostCard("h1", "Mac", FfiConnectionState.DISCONNECTED)))
        assertEquals(1, singleOffline.offline)
        assertTrue(singleOffline.shouldShowPill)

        val singleConnecting = computeFleetHealthSummary(listOf(hostCard("h1", "Mac", FfiConnectionState.CONNECTING_RELAY)))
        assertEquals(1, singleConnecting.connecting)
        assertTrue(singleConnecting.shouldShowPill)

        val multiMixed = computeFleetHealthSummary(
            listOf(
                hostCard("h1", "Mac", FfiConnectionState.ONLINE_DIRECT),
                hostCard("h2", "Linux", FfiConnectionState.ONLINE_RELAY),
                hostCard("h3", "GPU", FfiConnectionState.DISCONNECTED),
            ),
        )
        assertEquals(3, multiMixed.total)
        assertEquals(2, multiMixed.online)
        assertEquals(1, multiMixed.offline)
        assertTrue(multiMixed.shouldShowPill)
    }

    @Test
    fun multiHostSidebarProjectionKeepsAllHostsOrderAndDeduplicatesPinnedAgainstAttention() {
        val convA = sidebarConversation("host_a", "ag_1", isPinned = true)
        val convB = sidebarConversation("host_b", "ag_1", isPinned = true) // same agentId on another host!
        val convB2 = sidebarConversation("host_b", "ag_2", isPinned = true)

        val sidebar = FfiFleetSidebar(
            revision = 1u,
            projects = listOf(
                projectGroup("p_a", "host_a", "orbit", conversations = listOf(convA)),
                projectGroup("home_a", "host_a", "Home", isHome = true, conversations = emptyList()),
                projectGroup("p_b", "host_b", "orbit-server", conversations = listOf(convB, convB2)),
                projectGroup("home_b", "host_b", "Home", isHome = true, conversations = listOf(convB2)),
            ),
            launchpadProjects = emptyList(),
            needsAttention = listOf(convA),
            pinnedConversations = listOf(convA, convB, convB2),
            sort = FfiSidebarProjectSort.RECENT,
            filter = FfiSidebarThreadFilter.ALL,
        )

        val normal = projectMultiHostSidebar(sidebar, normalizedQuery = "")
        // All-host projects preserved in exact Core order, excluding empty home workspace only
        assertEquals(listOf("p_a", "p_b", "home_b"), normal.projectGroups.map { it.id })
        assertEquals(listOf("host_a" to "ag_1"), normal.needsAttentionItems.map { it.hostId to it.agent.agentId })
        // host_a::ag_1 deduplicated from pinned; host_b::ag_1 retained because hostId differs!
        assertEquals(
            listOf("host_b" to "ag_1", "host_b" to "ag_2"),
            normal.pinnedItems.map { it.hostId to it.agent.agentId },
        )

        // When search query is non-empty, Needs Attention & Pinned collapse while projects remain
        val searching = projectMultiHostSidebar(sidebar, normalizedQuery = "orbit")
        assertEquals(3, searching.projectGroups.size)
        assertTrue(searching.needsAttentionItems.isEmpty())
        assertTrue(searching.pinnedItems.isEmpty())
    }

    @Test
    fun sidebarSelectionPredicatesRequireMatchingHostId() {
        assertTrue(
            isSidebarConversationSelected(
                hostId = "host_a",
                agentId = "ag_1",
                selectedHostId = "host_a",
                selectedAgentId = "ag_1",
                isNewSessionMode = false,
                showGlobalOverview = false,
            ),
        )
        assertFalse(
            isSidebarConversationSelected(
                hostId = "host_b",
                agentId = "ag_1",
                selectedHostId = "host_a",
                selectedAgentId = "ag_1",
                isNewSessionMode = false,
                showGlobalOverview = false,
            ),
        )
        assertFalse(
            isSidebarConversationSelected(
                hostId = "host_a",
                agentId = "ag_1",
                selectedHostId = "host_a",
                selectedAgentId = "ag_1",
                isNewSessionMode = true,
                showGlobalOverview = false,
            ),
        )
        assertTrue(
            isSidebarProjectActive(
                groupHostId = "host_a",
                groupPrimaryCwd = "/code/orbit",
                selectedHostId = "host_a",
                activeCwd = "/code/orbit/",
            ),
        )
        assertFalse(
            isSidebarProjectActive(
                groupHostId = "host_b",
                groupPrimaryCwd = "/code/orbit",
                selectedHostId = "host_a",
                activeCwd = "/code/orbit",
            ),
        )
    }

    @Test
    fun uiStateAggregatesAndDeduplicatesArchivedSessionsAcrossAllHosts() {
        val h1 = hostCard("host_a", "Mac Studio")
        val h2 = hostCard("host_b", "Linux Box")
        val agOld = agentCard("ag_old", archivedAt = "2026-12-01T08:00:00Z")
        val agMid = agentCard("ag_mid", archivedAt = "2026-12-03T12:00:00Z")
        val agNew = agentCard("ag_new", archivedAt = "2026-12-04T09:30:00Z")

        val d1 = hostDetail(h1, revision = 5u, archived = listOf(agOld, agNew))
        val d2 = hostDetail(h2, revision = 3u, archived = listOf(agMid))

        val state = OrbitUiState(
            hosts = listOf(h1, h2),
            selectedHostId = "host_a",
            hostDetail = d1,
            hostDetailsByHostId = mapOf("host_a" to d1, "host_b" to d2),
        )

        assertEquals(d1, state.detailForHost("host_a"))
        assertEquals(d2, state.detailForHost("host_b"))
        assertEquals(3, state.totalArchivedAgentsCount)
        assertEquals(
            listOf(
                "host_a" to "ag_new",
                "host_b" to "ag_mid",
                "host_a" to "ag_old",
            ),
            state.allArchivedAgents.map { (hid, ag) -> hid to ag.agentId },
        )
    }

    @Test
    fun scopedComposerTransitionIsolatesAttachmentsQuotesMentionsAndTextAcrossHosts() {
        val hostAComposer = ComposerDraftState(
            text = "Draft on host A",
            mentionedFiles = listOf("src/secret_a.kt"),
            stagedAttachments = listOf(
                StagedAttachmentItem(
                    id = "att_a",
                    path = "/tmp/a.png",
                    filename = "a.png",
                    sizeBytes = 128L,
                    isImage = true,
                    previewBytes = ByteArray(1),
                ),
            ),
            includeGitDiff = true,
            includeTerminal = true,
            activeSlashCommand = "/review",
            quotedSnippets = listOf(
                QuotedDiffSnippet(
                    id = "q_a",
                    path = "src/secret_a.kt",
                    lineLabel = "L1",
                    content = "secret",
                ),
            ),
            extraDirs = listOf("/extra/a"),
            worktreeBranch = "feat/a",
        )
        val savedAExtras = hostAComposer.extractScopedExtras()
        assertFalse(savedAExtras.isEmpty)

        // Switching to Host B with no saved draft clears text, attachments, quotes, mentions, slash cmd, and extraDirs
        val switchedToB = applyScopedComposerTransition(
            base = hostAComposer,
            restoredText = "",
            restoredExtras = null,
        )
        assertEquals("", switchedToB.text)
        assertTrue(switchedToB.mentionedFiles.isEmpty())
        assertTrue(switchedToB.stagedAttachments.isEmpty())
        assertTrue(switchedToB.quotedSnippets.isEmpty())
        assertFalse(switchedToB.includeGitDiff)
        assertFalse(switchedToB.includeTerminal)
        assertEquals(null, switchedToB.activeSlashCommand)
        assertTrue(switchedToB.extraDirs.isEmpty())
        assertEquals(null, switchedToB.worktreeBranch)

        // Switching back to Host A restores full composer state intact
        val restoredA = applyScopedComposerTransition(
            base = switchedToB,
            restoredText = "Draft on host A",
            restoredExtras = savedAExtras,
        )
        assertEquals("Draft on host A", restoredA.text)
        assertEquals(listOf("src/secret_a.kt"), restoredA.mentionedFiles)
        assertEquals(1, restoredA.stagedAttachments.size)
        assertEquals(1, restoredA.quotedSnippets.size)
        assertEquals("/review", restoredA.activeSlashCommand)

        // Schedule run history cache keys isolate identical schedule IDs across hosts
        assertTrue(scheduleRunsCacheKey("host_a", "sched-1") != scheduleRunsCacheKey("host_b", "sched-1"))
    }

    @Test
    fun delayedAttachmentStagingCompletionAppliesToSameDraftAndIsolatesAcrossHosts() {
        val hostA = hostCard("host_a", "Host A")
        val hostB = hostCard("host_b", "Host B")
        val originScopeA = buildComposerScopeKey(hostId = "host_a", agentId = null, isNewSession = true)
        assertEquals("host_a::__draft__", originScopeA)

        val uploadedFromA = StagedAttachmentItem(
            id = "att_a_delayed",
            path = "/remote/a/img.png",
            filename = "img.png",
            sizeBytes = 256L,
            isImage = true,
            previewBytes = ByteArray(2),
        )

        // 1. User stays on the same new-session draft on Host A: attachment lands in live composer
        //    and clears isStagingAttachment (never misrouted to background cache).
        val liveDraftOnHostA = OrbitUiState(
            hosts = listOf(hostA, hostB),
            selectedHostId = "host_a",
            selectedAgentId = null,
            isNewSessionMode = true,
            composer = ComposerDraftState(
                text = "Draft on A",
                isStagingAttachment = true,
            ),
        )
        val sameDraftSuccess = applyStagedAttachmentCompletionAtomic(
            prev = liveDraftOnHostA,
            originHostId = "host_a",
            originScope = originScopeA,
            item = uploadedFromA,
        )
        assertEquals(listOf(uploadedFromA), sameDraftSuccess.composer.stagedAttachments)
        assertFalse(sameDraftSuccess.composer.isStagingAttachment)
        assertTrue(sameDraftSuccess.composerExtrasByScope.isEmpty())

        val sameDraftFailure = applyStagedAttachmentCompletionAtomic(
            prev = liveDraftOnHostA,
            originHostId = "host_a",
            originScope = originScopeA,
            item = null,
        )
        assertTrue(sameDraftFailure.composer.stagedAttachments.isEmpty())
        assertFalse(sameDraftFailure.composer.isStagingAttachment)

        // 2. Order A: Upload commits while user is on Host B -> caches atomically in OrbitUiState,
        //    leaves Host B's live composer & spinner untouched; switching B -> A restores attachment
        //    directly into Host A's live composer without losing it on subsequent draft saves.
        val liveOnHostB = OrbitUiState(
            hosts = listOf(hostA, hostB),
            selectedHostId = "host_b",
            selectedAgentId = "ag_b",
            isNewSessionMode = false,
            composer = ComposerDraftState(
                text = "Working on B",
                isStagingAttachment = true,
            ),
        )
        val crossHostSuccess = applyStagedAttachmentCompletionAtomic(
            prev = liveOnHostB,
            originHostId = "host_a",
            originScope = originScopeA,
            item = uploadedFromA,
        )
        assertTrue(crossHostSuccess.composer.stagedAttachments.isEmpty())
        assertTrue(crossHostSuccess.composer.isStagingAttachment)
        assertEquals("Working on B", crossHostSuccess.composer.text)
        assertEquals(
            listOf(uploadedFromA),
            crossHostSuccess.composerExtrasByScope[originScopeA]?.stagedAttachments,
        )

        val (restoredOnA, extrasAfterReturnToA) = transitionScopedComposerInState(
            prev = crossHostSuccess,
            nextScope = originScopeA,
            restoredText = "Draft on A",
        )
        assertEquals(listOf(uploadedFromA), restoredOnA.stagedAttachments)
        assertEquals("Draft on A", restoredOnA.text)
        // Switching A -> B again preserves Host A's attachment in extras
        val stateBackOnA = crossHostSuccess.copy(
            selectedHostId = "host_a",
            selectedAgentId = null,
            isNewSessionMode = true,
            composer = restoredOnA,
            composerExtrasByScope = extrasAfterReturnToA,
        )
        val (_, extrasAfterLeavingA) = transitionScopedComposerInState(
            prev = stateBackOnA,
            nextScope = buildComposerScopeKey("host_b", "ag_b", false),
            restoredText = "Working on B",
        )
        assertEquals(listOf(uploadedFromA), extrasAfterLeavingA[originScopeA]?.stagedAttachments)

        // 3. Order B (B -> A commits before upload CAS retries): upload sees liveScope == originScopeA
        //    and appends directly to Host A's live composer without caching behind its back.
        val (composerReturnedEarly, extrasReturnedEarly) = transitionScopedComposerInState(
            prev = liveOnHostB,
            nextScope = originScopeA,
            restoredText = "Draft on A",
        )
        val returnedEarlyState = liveOnHostB.copy(
            selectedHostId = "host_a",
            selectedAgentId = null,
            isNewSessionMode = true,
            composer = composerReturnedEarly,
            composerExtrasByScope = extrasReturnedEarly,
        )
        val uploadRetriesAfterReturnToA = applyStagedAttachmentCompletionAtomic(
            prev = returnedEarlyState,
            originHostId = "host_a",
            originScope = originScopeA,
            item = uploadedFromA,
        )
        assertEquals(listOf(uploadedFromA), uploadRetriesAfterReturnToA.composer.stagedAttachments)
        assertFalse(uploadRetriesAfterReturnToA.composer.isStagingAttachment)

        // 4. Delayed failure from Host A MUST NOT clear Host B's live isStagingAttachment spinner.
        val crossHostFailure = applyStagedAttachmentCompletionAtomic(
            prev = liveOnHostB,
            originHostId = "host_a",
            originScope = originScopeA,
            item = null,
        )
        assertTrue(crossHostFailure.composer.isStagingAttachment)

        // 5. If Host A was unpaired before upload finished, the delayed attachment is dropped cleanly.
        val afterUnpair = applyStagedAttachmentCompletionAtomic(
            prev = liveOnHostB.copy(hosts = listOf(hostB)),
            originHostId = "host_a",
            originScope = originScopeA,
            item = uploadedFromA,
        )
        assertTrue(afterUnpair.composerExtrasByScope.isEmpty())
    }
}
