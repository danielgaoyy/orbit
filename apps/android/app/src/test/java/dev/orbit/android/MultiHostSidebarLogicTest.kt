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
import dev.orbit.android.ui.shell.OrbitDrawerGestureArbitration
import dev.orbit.android.ui.shell.OrbitDrawerPanLock
import dev.orbit.android.ui.shell.OrbitHeaderDisplayInput
import dev.orbit.android.ui.shell.OrbitHeaderSubtitleKind
import dev.orbit.android.ui.shell.OrbitHostLabelInput
import dev.orbit.android.ui.shell.computeFleetHealthSummary
import dev.orbit.android.ui.shell.formatCompactHostCardLabel
import dev.orbit.android.ui.shell.formatCompactHostLabel
import dev.orbit.android.ui.shell.formatCompactHostLabelForHost
import dev.orbit.android.ui.shell.isOrbitWorkspaceCwdUnset
import dev.orbit.android.ui.shell.isSidebarConversationSelected
import dev.orbit.android.ui.shell.isSidebarProjectActive
import dev.orbit.android.ui.shell.orbitHeaderBasenameOfCwd
import dev.orbit.android.ui.shell.projectMultiHostSidebar
import dev.orbit.android.ui.shell.resolveDisambiguatedHostLabels
import dev.orbit.android.ui.shell.resolveOrbitHeaderDisplayModel
import dev.orbit.android.ui.shell.resolveOrbitHeaderSubtitleParts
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
        hostname: String = id,
        customDirectEndpoint: String? = null,
        directEndpoints: List<String> = emptyList(),
        relayUrl: String? = null,
    ): FfiHostCard = FfiHostCard(
        hostId = id,
        displayName = name,
        hostname = hostname,
        customName = null,
        sshAlias = null,
        routeMode = FfiHostRouteMode.AUTO,
        remoteDaemonPort = 6868u,
        customDirectEndpoint = customDirectEndpoint,
        viaSshTunnel = false,
        lastPingMs = null,
        daemonVersion = null,
        daemonProtocolVersion = 1u,
        clientProtocolVersion = 1u,
        osArch = null,
        daemonPubkeyB64 = "",
        directEndpoints = directEndpoints,
        relayUrl = relayUrl,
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

    @Test
    fun formatCompactHostLabelStripsLocalSuffixCompactsLongFqdnsAndPreservesIps() {
        // Case-insensitive `.local` stripping when prefix length >= 2
        assertEquals("MacBook-Pro", formatCompactHostLabel("  MacBook-Pro.local  "))
        assertEquals("Mac-Studio", formatCompactHostLabel("Mac-Studio.LOCAL"))
        assertEquals("ab", formatCompactHostLabel("ab.Local"))
        assertEquals("dev.lab", formatCompactHostLabel("dev.lab.local"))

        // Fallback to hostname when displayName is blank
        assertEquals("studio", formatCompactHostLabel("   ", hostname = "studio.local"))
        assertEquals("", formatCompactHostLabel("", hostname = ""))

        // Guard short `.local` prefixes and malformed double dots
        assertEquals("a.local", formatCompactHostLabel("a.local"))
        assertEquals(".local", formatCompactHostLabel(".local"))
        assertEquals("mac..local", formatCompactHostLabel("mac..local"))

        // Preserve IPv4, IPv6, colon strings, and display names containing whitespace
        assertEquals("192.168.1.42", formatCompactHostLabel("192.168.1.42"))
        assertEquals("10.0.0.1", formatCompactHostLabel("10.0.0.1"))
        assertEquals("fe80::1", formatCompactHostLabel("fe80::1"))
        assertEquals("::1", formatCompactHostLabel("::1"))
        assertEquals("mac.local:6868", formatCompactHostLabel("mac.local:6868"))
        assertEquals("Jess's MacBook Pro", formatCompactHostLabel("Jess's MacBook Pro"))
        assertEquals("Studio Mac.local", formatCompactHostLabel("Studio Mac.local"))

        // Conservative FQDN compaction (> 24 chars AND >= 3 dot labels AND first label >= 2)
        assertEquals("api.prod.internal", formatCompactHostLabel("api.prod.internal"))
        assertEquals("dev.corp-engineering.com", formatCompactHostLabel("dev.corp-engineering.com"))
        assertEquals(
            "very-long-single-subdomain.com",
            formatCompactHostLabel("very-long-single-subdomain.com"),
        )
        assertEquals(
            "a.very-long-sub.example.com",
            formatCompactHostLabel("a.very-long-sub.example.com"),
        )
        assertEquals("dev", formatCompactHostLabel("dev.us-east.internal.corp"))
        assertEquals("dev", formatCompactHostLabel("dev.us-east.internal.corp.local"))
        assertEquals(
            "ip-172-31-10-220",
            formatCompactHostLabel("ip-172-31-10-220.ap-southeast-1.compute.internal"),
        )
    }

    @Test
    fun hostLabelDisambiguationResolvesDnsEndpointAndHostIdCollisions() {
        assertEquals(emptyMap<String, String>(), resolveDisambiguatedHostLabels(emptyList()))

        // Duplicate hostId must not falsely self-collide
        val single = OrbitHostLabelInput(hostId = "h1", displayName = "Studio.local")
        assertEquals(mapOf("h1" to "Studio"), resolveDisambiguatedHostLabels(listOf(single, single)))

        // Fallback to hostId when both displayName and hostname are empty
        val anonymous = OrbitHostLabelInput(hostId = "node-7788", displayName = " ", hostname = "")
        assertEquals("node-7788", formatCompactHostLabelForHost(anonymous, listOf(anonymous)))

        // FQDN collision keeps unique distinguishing DNS labels by stripping shared trailing labels
        val east = OrbitHostLabelInput(hostId = "h-east", displayName = "dev.us-east.internal.corp")
        val west = OrbitHostLabelInput(hostId = "h-west", displayName = "dev.eu-west.internal.corp")
        val fqdnMap = resolveDisambiguatedHostLabels(listOf(east, west))
        assertEquals("dev.us-east", fqdnMap["h-east"])
        assertEquals("dev.eu-west", fqdnMap["h-west"])

        // Avoids trimming into another peer's existing compacted label
        val localEast = OrbitHostLabelInput(hostId = "h-local", displayName = "dev.us-east.local")
        val threeWay = resolveDisambiguatedHostLabels(listOf(east, west, localEast))
        assertEquals("dev.us-east.internal.corp", threeWay["h-east"])
        assertEquals("dev.eu-west", threeWay["h-west"])
        assertEquals("dev.us-east", threeWay["h-local"])

        // `.local` vs bare hostname collision preserves `.local` on the mDNS host
        val mdns = OrbitHostLabelInput(hostId = "h-mdns", displayName = "MacBook.local")
        val bare = OrbitHostLabelInput(hostId = "h-bare", displayName = "MacBook")
        val localVsBare = resolveDisambiguatedHostLabels(listOf(mdns, bare))
        assertEquals("MacBook.local", localVsBare["h-mdns"])
        assertEquals("MacBook", localVsBare["h-bare"])

        // Identical display names with distinct fallback endpoints use endpoint disambiguation
        val ep1 = OrbitHostLabelInput(
            hostId = "a1b2c3",
            displayName = "Office Mac",
            fallbackEndpoint = "http://192.168.1.10:6868",
        )
        val ep2 = OrbitHostLabelInput(
            hostId = "d4e5f6",
            displayName = "Office Mac",
            fallbackEndpoint = "192.168.1.20:6868",
        )
        val epMap = resolveDisambiguatedHostLabels(listOf(ep1, ep2))
        assertEquals("Office Mac · 192.168.1.10:6868", epMap["a1b2c3"])
        assertEquals("Office Mac · 192.168.1.20:6868", epMap["d4e5f6"])

        // Outside clash with an endpoint candidate falls back cleanly to `#hostId`
        val outsideClash = OrbitHostLabelInput(
            hostId = "z9y8x7",
            displayName = "Office Mac · 192.168.1.10:6868",
        )
        val clashMap = resolveDisambiguatedHostLabels(listOf(ep1, ep2, outsideClash))
        assertEquals("Office Mac #a1b2", clashMap["a1b2c3"])
        assertEquals("Office Mac #d4e5", clashMap["d4e5f6"])
        assertEquals("Office Mac · 192.168.1.10:6868", clashMap["z9y8x7"])

        // Endpoint without explicit port avoids fabricating `:0`
        val epNoPort1 = OrbitHostLabelInput(
            hostId = "a1b2",
            displayName = "Runner",
            fallbackEndpoint = "https://runner-a.example.com",
        )
        val epNoPort2 = OrbitHostLabelInput(
            hostId = "c3d4",
            displayName = "Runner",
            fallbackEndpoint = "https://runner-b.example.com",
        )
        val epNoPortMap = resolveDisambiguatedHostLabels(listOf(epNoPort1, epNoPort2))
        assertEquals("Runner · runner-a.example.com", epNoPortMap["a1b2"])
        assertEquals("Runner · runner-b.example.com", epNoPortMap["c3d4"])

        // Identical or missing endpoints fall back to short `#hostId` suffix
        val sameEp1 = OrbitHostLabelInput(
            hostId = "abcd9999",
            displayName = "Mac.local",
            fallbackEndpoint = "http://127.0.0.1:6868",
        )
        val sameEp2 = OrbitHostLabelInput(
            hostId = "efgh8888",
            displayName = "Mac.local",
            fallbackEndpoint = "http://127.0.0.1:6868",
        )
        val idMap = resolveDisambiguatedHostLabels(listOf(sameEp1, sameEp2))
        assertEquals("Mac #abcd", idMap["abcd9999"])
        assertEquals("Mac #efgh", idMap["efgh8888"])

        // Shared 4-char prefix falls back to unique 4-char suffix or longer prefix
        val sharedPref1 = OrbitHostLabelInput(hostId = "host-1111", displayName = "BuildBox")
        val sharedPref2 = OrbitHostLabelInput(hostId = "host-2222", displayName = "BuildBox")
        val prefMap = resolveDisambiguatedHostLabels(listOf(sharedPref1, sharedPref2))
        assertEquals("BuildBox #1111", prefMap["host-1111"])
        assertEquals("BuildBox #2222", prefMap["host-2222"])

        val sharedBoth1 = OrbitHostLabelInput(hostId = "host-1-prod", displayName = "BuildBox")
        val sharedBoth2 = OrbitHostLabelInput(hostId = "host-2-prod", displayName = "BuildBox")
        val bothMap = resolveDisambiguatedHostLabels(listOf(sharedBoth1, sharedBoth2))
        assertEquals("BuildBox #host-1", bothMap["host-1-prod"])
        assertEquals("BuildBox #host-2", bothMap["host-2-prod"])

        // `formatCompactHostLabelForHost` handles empty peers and target absent from `allHosts`
        assertEquals("dev", formatCompactHostLabelForHost(east))
        assertEquals("dev.us-east", formatCompactHostLabelForHost(east, listOf(west)))

        // `formatCompactHostCardLabel` sanitizes fake-IP TUN / link-local endpoints and shared relays
        val cardLan1 = hostCard(
            id = "card1111",
            name = "Studio.local",
            directEndpoints = listOf("ws://198.18.0.1:6868", "ws://169.254.1.9:6868", "ws://192.168.10.5:6868"),
        )
        val cardLan2 = hostCard(
            id = "card2222",
            name = "Studio.local",
            customDirectEndpoint = "ws://192.168.10.6:6868",
            directEndpoints = listOf("ws://192.168.10.99:6868"),
        )
        assertEquals("Studio", formatCompactHostCardLabel(cardLan1))
        assertEquals("Studio · 192.168.10.5:6868", formatCompactHostCardLabel(cardLan1, listOf(cardLan1, cardLan2)))
        assertEquals("Studio · 192.168.10.6:6868", formatCompactHostCardLabel(cardLan2, listOf(cardLan1, cardLan2)))

        val relayCard1 = hostCard(id = "r1a2-host", name = "Mini.local", relayUrl = "https://relay.orbit.dev")
        val relayCard2 = hostCard(id = "r3b4-host", name = "Mini.local", relayUrl = "https://relay.orbit.dev")
        assertEquals("Mini #r1a2", formatCompactHostCardLabel(relayCard1, listOf(relayCard1, relayCard2)))
        assertEquals("Mini #r3b4", formatCompactHostCardLabel(relayCard2, listOf(relayCard1, relayCard2)))
    }

    @Test
    fun drawerGestureArbitrationHandlesMidScrollReversalLeftEdgeRtlAndClose() {
        assertEquals(0.5f, OrbitDrawerGestureArbitration.LEFT_EDGE_EPSILON_PX, 0f)

        // Without horizontal scroll range
        assertEquals(
            OrbitDrawerPanLock.ALLOW_DRAWER,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = false,
                leadingScrollOffsetPx = 40f,
                dx = 12f,
                dy = 10f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.UNDECIDED,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = false,
                leadingScrollOffsetPx = 0f,
                dx = 10f,
                dy = 10f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.UNDECIDED,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = false,
                leadingScrollOffsetPx = 0f,
                dx = -16f,
                dy = 0f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.UNDECIDED,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = false,
                leadingScrollOffsetPx = 0f,
                dx = Float.NaN,
                dy = 0f,
            ),
        )

        // Mid-scroll locks entire gesture to horizontal scroll even on strong rightward drag
        assertEquals(
            OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 0.51f,
                dx = 30f,
                dy = 0f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 24f,
                dx = 0f,
                dy = 0f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = Float.POSITIVE_INFINITY,
                dx = 20f,
                dy = 0f,
            ),
        )

        // Initial leftward drag at exact left edge locks entire gesture (blocks mid-stroke reversal)
        assertEquals(
            OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 0f,
                dx = -0.6f,
                dy = 0f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.UNDECIDED,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 0f,
                dx = -0.5f,
                dy = 0f,
            ),
        )

        // Fresh rightward drag at exact left edge (<= 0.5px) with horizontal dominance opens drawer
        assertEquals(
            OrbitDrawerPanLock.ALLOW_DRAWER,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 0f,
                dx = 12f,
                dy = 10f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.ALLOW_DRAWER,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 0.5f,
                dx = 14f,
                dy = 0f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.UNDECIDED,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 0f,
                dx = 11f,
                dy = 10f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.UNDECIDED,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 0f,
                dx = 2f,
                dy = 28f,
            ),
        )

        // RTL open mirroring (forward is negative dx)
        assertEquals(
            OrbitDrawerPanLock.ALLOW_DRAWER,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 0f,
                dx = -16f,
                dy = 0f,
                isRtl = true,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 0f,
                dx = 0.8f,
                dy = 0f,
                isRtl = true,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL,
            OrbitDrawerGestureArbitration.evaluateOpenStart(
                hasHorizontalScrollRange = true,
                leadingScrollOffsetPx = 4f,
                dx = -24f,
                dy = 0f,
                isRtl = true,
            ),
        )

        // Symmetric close protection (LTR closes leftward, RTL closes rightward)
        assertEquals(
            OrbitDrawerPanLock.ALLOW_DRAWER,
            OrbitDrawerGestureArbitration.evaluateCloseStart(
                hasHorizontalScrollRange = false,
                trailingScrollOffsetPx = 20f,
                dx = -16f,
                dy = 0f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.UNDECIDED,
            OrbitDrawerGestureArbitration.evaluateCloseStart(
                hasHorizontalScrollRange = false,
                trailingScrollOffsetPx = 0f,
                dx = 16f,
                dy = 0f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL,
            OrbitDrawerGestureArbitration.evaluateCloseStart(
                hasHorizontalScrollRange = true,
                trailingScrollOffsetPx = 8f,
                dx = -24f,
                dy = 0f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL,
            OrbitDrawerGestureArbitration.evaluateCloseStart(
                hasHorizontalScrollRange = true,
                trailingScrollOffsetPx = 0f,
                dx = 0.8f,
                dy = 0f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.ALLOW_DRAWER,
            OrbitDrawerGestureArbitration.evaluateCloseStart(
                hasHorizontalScrollRange = true,
                trailingScrollOffsetPx = 0.5f,
                dx = -14f,
                dy = 0f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.UNDECIDED,
            OrbitDrawerGestureArbitration.evaluateCloseStart(
                hasHorizontalScrollRange = true,
                trailingScrollOffsetPx = 0f,
                dx = -10f,
                dy = 12f,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.ALLOW_DRAWER,
            OrbitDrawerGestureArbitration.evaluateCloseStart(
                hasHorizontalScrollRange = true,
                trailingScrollOffsetPx = 0f,
                dx = 16f,
                dy = 0f,
                isRtl = true,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL,
            OrbitDrawerGestureArbitration.evaluateCloseStart(
                hasHorizontalScrollRange = true,
                trailingScrollOffsetPx = 0f,
                dx = -0.8f,
                dy = 0f,
                isRtl = true,
            ),
        )
        assertEquals(
            OrbitDrawerPanLock.LOCK_TO_HORIZONTAL_SCROLL,
            OrbitDrawerGestureArbitration.evaluateCloseStart(
                hasHorizontalScrollRange = true,
                trailingScrollOffsetPx = 4f,
                dx = 24f,
                dy = 0f,
                isRtl = true,
            ),
        )
    }

    @Test
    fun headerCwdUnsetGuardsTrailingSlashesAndSubtitlePartsSplitSegments() {
        for (unsetPath in listOf("", "   ", "~", "~/", "~//", "~\\", "  ~/\\  ")) {
            assertTrue("Expected unset for '$unsetPath'", isOrbitWorkspaceCwdUnset(unsetPath))
            assertEquals("", orbitHeaderBasenameOfCwd(unsetPath))
        }
        assertFalse(isOrbitWorkspaceCwdUnset("/"))
        assertEquals("/", orbitHeaderBasenameOfCwd("/"))
        assertEquals("/", orbitHeaderBasenameOfCwd("///"))
        assertFalse(isOrbitWorkspaceCwdUnset("C:\\"))
        assertEquals("C:", orbitHeaderBasenameOfCwd("C:\\"))
        assertEquals("orbit", orbitHeaderBasenameOfCwd("C:\\code\\orbit\\"))
        assertEquals("orbit", orbitHeaderBasenameOfCwd("~/orbit/"))

        val tildeSlashModel = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                agentTitle = "Chat",
                activeCwd = "~/",
                hostName = "Studio",
                hostCount = 2,
            ),
        )
        assertTrue(tildeSlashModel.isCwdUnset)
        assertEquals(OrbitHeaderSubtitleKind.HOST_SELECT_PROJECT, tildeSlashModel.subtitleKind)
        val selectParts = resolveOrbitHeaderSubtitleParts(tildeSlashModel)
        assertTrue(selectParts.isSplit)
        assertEquals("Studio", selectParts.leadingText)
        assertEquals("·", selectParts.separator)
        assertTrue(selectParts.trailingIsSelectProject)

        val hostRepoModel = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                agentTitle = "Refactor",
                activeCwd = "/code/orbit",
                hostName = "Studio",
                hostCount = 2,
            ),
        )
        val hostRepoParts = resolveOrbitHeaderSubtitleParts(hostRepoModel)
        assertTrue(hostRepoParts.isSplit)
        assertEquals("Studio", hostRepoParts.leadingText)
        assertEquals("/", hostRepoParts.separator)
        assertEquals("orbit", hostRepoParts.trailingText)
        assertFalse(hostRepoParts.trailingIsSelectProject)

        val hostWorktreeModel = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                agentTitle = "Worktree",
                activeCwd = "/code/orbit",
                hostName = "Studio",
                hostCount = 2,
                gitBranch = "feat/header",
                isWorktree = true,
            ),
        )
        val hostWorktreeParts = resolveOrbitHeaderSubtitleParts(hostWorktreeModel)
        assertTrue(hostWorktreeParts.isSplit)
        assertEquals("Studio", hostWorktreeParts.leadingText)
        assertEquals("·", hostWorktreeParts.separator)
        assertEquals("feat/header", hostWorktreeParts.trailingText)

        val repoBranchModel = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                agentTitle = "Fix",
                activeCwd = "/code/orbit",
                hostName = "Studio",
                hostCount = 1,
                gitBranch = "main",
            ),
        )
        val repoBranchParts = resolveOrbitHeaderSubtitleParts(repoBranchModel)
        assertTrue(repoBranchParts.isSplit)
        assertEquals("orbit", repoBranchParts.leadingText)
        assertEquals("·", repoBranchParts.separator)
        assertEquals("main", repoBranchParts.trailingText)

        val repoOnlyModel = resolveOrbitHeaderDisplayModel(
            OrbitHeaderDisplayInput(
                hasPairedHosts = true,
                agentTitle = "Fix",
                activeCwd = "/code/orbit",
                hostName = "Studio",
                hostCount = 1,
            ),
        )
        val repoOnlyParts = resolveOrbitHeaderSubtitleParts(repoOnlyModel)
        assertFalse(repoOnlyParts.isSplit)
        assertEquals("orbit", repoOnlyParts.trailingText)
    }
}
