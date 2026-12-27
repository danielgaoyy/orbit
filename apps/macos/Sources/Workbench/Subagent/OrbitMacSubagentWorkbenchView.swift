import AppKit
import Foundation
import SwiftUI

// MARK: - Subagent Workbench View (Cross-Host Lineage, Live Provider-Native Turns, Scoped Composer)

struct OrbitMacSubagentWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let targetAgentId: String?
    var providerSubagentId: String? = nil
    var parentAgentId: String? = nil
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @State private var subagentStageController = OrbitMacStageConversationController()
    @State private var pinOwnerId: String = "subagent-\(UUID().uuidString)"
    @State private var currentlyPinnedScope: OrbitSessionScopeKey? = nil
    @State private var providerRouter: OrbitMacStageActionRouter

    @Environment(\.colorScheme) private var colorScheme

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        targetAgentId: String? = nil,
        providerSubagentId: String? = nil,
        parentAgentId: String? = nil,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.targetAgentId = targetAgentId ?? tab?.targetId
        self.providerSubagentId = providerSubagentId ?? tab?.providerSubagentId
        self.parentAgentId = parentAgentId ?? tab?.parentAgentId
        self.tab = tab
        self.paneSlot = paneSlot
        let initialHost = tab?.parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? tab?.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialParent = (parentAgentId ?? tab?.parentAgentId)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let initialCwd = tab?.cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        self._providerRouter = State(
            initialValue: Self.makeProviderRouter(
                store: store,
                hostId: initialHost,
                parentAgentId: initialParent,
                cwd: initialCwd
            )
        )
    }

    @MainActor
    static func makeProviderRouter(
        store: OrbitMacAppStore,
        hostId: String?,
        parentAgentId: String? = nil,
        cwd: String?
    ) -> OrbitMacStageActionRouter {
        let cleanHost = (hostId?.isEmpty == false) ? hostId : nil
        let cleanParent = (parentAgentId?.isEmpty == false) ? parentAgentId : nil
        let cleanCwd = (cwd?.isEmpty == false) ? cwd : nil
        let router = OrbitMacStageActionRouter(
            onOpenFile: { [weak store] path in
                store?.openInspectorTab(
                    .fileViewer,
                    title: OrbitPathLogic.basename(path),
                    targetId: path,
                    explicitHostId: cleanHost,
                    explicitCwd: cleanCwd
                )
            },
            onOpenDiff: { [weak store] path in
                store?.openInspectorTab(
                    .review,
                    title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"),
                    targetId: path,
                    explicitHostId: cleanHost,
                    explicitCwd: cleanCwd
                )
            },
            onOpenLink: { raw in
                if let url = URL(string: raw), OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                    NSWorkspace.shared.open(url)
                }
            },
            store: store,
            onOpenFileAtLine: { [weak store] path, line, endLine, col in
                store?.openFileAtLocation(
                    path: path,
                    line: line,
                    endLine: endLine,
                    column: col,
                    hostId: cleanHost,
                    cwd: cleanCwd
                )
            }
        )
        // Always pin `explicitScope` to the provider subagent's host so host-sensitive actions
        // (e.g. `OrbitMacTurnChangesBar` Reveal in Finder) never fall back to Main Stage's host.
        if let cleanHost {
            router.explicitScope = OrbitSessionScopeKey(
                hostId: cleanHost,
                agentId: cleanParent ?? "__provider_subagent__"
            )
        }
        router.explicitCwd = cleanCwd
        return router
    }

    private func resolveTargetScope(rawTarget: String?) -> (hostId: String, agentId: String) {
        let tabHost = tab?.hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackHost = (tabHost?.isEmpty == false ? tabHost : nil)
            ?? store.activeInspectorScope?.hostId
            ?? store.activeScope?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
            ?? ""
        guard let raw = rawTarget, !raw.isEmpty else {
            return (fallbackHost, "")
        }
        if let separatorRange = raw.range(of: "::") {
            let parsedHost = String(raw[..<separatorRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedAgent = String(raw[separatorRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (parsedHost.isEmpty ? fallbackHost : parsedHost, parsedAgent)
        }
        return (fallbackHost, raw)
    }

    private func findAgentAcrossFleet(agentId: String, preferredHostId: String) -> (hostId: String, card: FfiAgentCard)? {
        guard !agentId.isEmpty else { return nil }
        if !preferredHostId.isEmpty, let detail = store.fleet.hostDetailsById[preferredHostId] {
            if let card = detail.agents.first(where: { $0.agentId == agentId })
                ?? detail.archivedAgents.first(where: { $0.agentId == agentId }) {
                return (preferredHostId, card)
            }
        }
        for (hid, detail) in store.fleet.hostDetailsById where hid != preferredHostId {
            if let card = detail.agents.first(where: { $0.agentId == agentId })
                ?? detail.archivedAgents.first(where: { $0.agentId == agentId }) {
                return (hid, card)
            }
        }
        return nil
    }

    private func resolveEffectiveSelection() -> (
        hostId: String,
        parentHostId: String,
        managedAgentId: String?,
        providerSubagentId: String?,
        parentAgentId: String?,
        managedCard: FfiAgentCard?,
        providerDescriptor: FfiProviderSubagentDescriptor?
    ) {
        let parsed = resolveTargetScope(rawTarget: targetAgentId)
        let hostId = parsed.hostId
        let explicitProvId = providerSubagentId
        let explicitParentId = parentAgentId
        let tabParentHost = tab?.parentHostId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredParentHost = (tabParentHost?.isEmpty == false ? tabParentHost : nil) ?? hostId

        // 1. Explicit provider-native subagent descriptor
        if let provId = explicitProvId, !provId.isEmpty {
            let sameHostActiveAgent = (preferredParentHost == store.activeScope?.hostId) ? store.activeScope?.agentId : nil
            let resolvedParent = explicitParentId ?? sameHostActiveAgent ?? parsed.agentId
            let parentHostDetail = store.fleet.hostDetailsById[preferredParentHost] ?? store.fleet.hostDetailsById[hostId]
            let descriptor = parentHostDetail?.providerSubagents[resolvedParent]?.first(where: { $0.subagentId == provId })
                ?? parentHostDetail?.providerSubagents.values.flatMap({ $0 }).first(where: { $0.subagentId == provId })
            return (
                preferredParentHost,
                preferredParentHost,
                nil,
                provId,
                descriptor?.parentAgentId ?? resolvedParent,
                nil,
                descriptor
            )
        }

        // 2. Managed Orbit agent card (supports cross-host lookup)
        let candidateId = parsed.agentId
        if !candidateId.isEmpty, let located = findAgentAcrossFleet(agentId: candidateId, preferredHostId: hostId) {
            let card = located.card
            let resolvedParent = card.parentAgentId ?? explicitParentId
            let resolvedParentHost: String = {
                if let pid = resolvedParent, let pLoc = findAgentAcrossFleet(agentId: pid, preferredHostId: preferredParentHost) {
                    return pLoc.hostId
                }
                return preferredParentHost
            }()
            return (located.hostId, resolvedParentHost, card.agentId, nil, resolvedParent, card, nil)
        }

        // 3. Fallback: check if `candidateId` matches a provider-native subagent descriptor
        if !candidateId.isEmpty {
            for probeHost in [preferredParentHost, hostId] where !probeHost.isEmpty {
                if let detail = store.fleet.hostDetailsById[probeHost] {
                    for (pId, list) in detail.providerSubagents {
                        if let desc = list.first(where: { $0.subagentId == candidateId }) {
                            return (probeHost, probeHost, nil, desc.subagentId, pId, nil, desc)
                        }
                    }
                }
            }
        }

        // 4. Managed scope fallback (may still be hydrating)
        return (hostId, preferredParentHost, candidateId.isEmpty ? nil : candidateId, nil, explicitParentId, nil, nil)
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let scopeCtx = OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
        let selection = resolveEffectiveSelection()
        let hostId = selection.hostId
        let parentHostId = selection.parentHostId

        let managedScope: OrbitSessionScopeKey? = {
            guard let agentId = selection.managedAgentId, !hostId.isEmpty, !agentId.isEmpty else { return nil }
            return OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        }()
        let parentScope: OrbitSessionScopeKey? = {
            guard let pId = selection.parentAgentId, !parentHostId.isEmpty, !pId.isEmpty else { return nil }
            return OrbitSessionScopeKey(hostId: parentHostId, agentId: pId)
        }()
        let desiredPinnedScope: OrbitSessionScopeKey? = managedScope ?? (selection.providerSubagentId != nil ? parentScope : nil)

        let displayTitle: String = {
            if let card = selection.managedCard {
                if !card.title.isEmpty { return card.title }
                if let handle = card.handle, !handle.isEmpty { return "@\(handle)" }
                return card.agentId
            }
            if let desc = selection.providerDescriptor {
                return desc.title.isEmpty ? desc.subagentId : desc.title
            }
            if let aid = selection.managedAgentId, !aid.isEmpty { return aid }
            if let pid = selection.providerSubagentId, !pid.isEmpty { return pid }
            return OrbitL10n.tr("Subagent")
        }()
        let isRunning: Bool = selection.managedCard?.isForegroundRunning
            ?? selection.managedCard?.isRunning
            ?? (selection.providerDescriptor?.status == .running)

        Group {
            // Main Subagent Body (Unified OrbitMacManagedConversationSurface — zero redundant sub-header)
            if let scope = managedScope {
                let managedStage = store.stagePool.existingStore(for: scope)
                let isLoadingStage = managedStage == nil
                    || (managedStage?.hasLoadedStage == false && managedStage?.turns.isEmpty == true)
                let showsEmptyOverlay = isLoadingStage || (managedStage?.turns.isEmpty == true)

                OrbitMacManagedConversationSurface(
                    store: store,
                    preferences: preferences,
                    controller: subagentStageController,
                    scope: scope,
                    showsEmptyOverlay: showsEmptyOverlay
                ) {
                    if isLoadingStage {
                        OrbitInspectorStateView(
                            kind: .loading,
                            title: OrbitL10n.tr("Loading subagent transcript…"),
                            palette: palette
                        )
                    } else {
                        OrbitInspectorStateView(
                            kind: .empty,
                            systemImage: "person.2.wave.2",
                            title: displayTitle,
                            message: isRunning
                                ? OrbitL10n.tr("Waiting for delegated subagent turns…")
                                : OrbitL10n.tr("No turns recorded yet."),
                            palette: palette
                        )
                    }
                } bottomDock: {
                    OrbitScopedAgentComposerDock(
                        store: store,
                        preferences: preferences,
                        scope: scope,
                        isBusy: isRunning,
                        palette: palette
                    )
                    .id(scope.storageKey)
                }
            } else if let provId = selection.providerSubagentId,
                      let pId = selection.parentAgentId,
                      !parentHostId.isEmpty
            {
                let parentAgentCwd = store.fleet.hostDetailsById[parentHostId]?.agents
                    .first(where: { $0.agentId == pId })?.cwd
                let scopedCwd = scopeCtx.validCwd
                    ?? OrbitMacAppStore.validNonHomeCwd(parentAgentCwd)
                    ?? scopeCtx.effectiveCwd
                OrbitProviderNativeSubagentTranscriptView(
                    store: store,
                    preferences: preferences,
                    parentHostId: parentHostId,
                    parentAgentId: pId,
                    subagentId: provId,
                    cwd: scopedCwd,
                    descriptor: selection.providerDescriptor,
                    router: providerRouter,
                    palette: palette
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                OrbitInspectorStateView(
                    kind: .empty,
                    systemImage: "person.2.wave.2",
                    title: OrbitL10n.tr("Select a subagent to inspect live output"),
                    palette: palette
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .onAppear {
            syncPinnedStageScope(desiredPinnedScope)
        }
        .onDisappear {
            releasePinnedStageScope()
        }
        .onChange(of: desiredPinnedScope) { _, nextScope in
            syncPinnedStageScope(nextScope)
        }
        .onChange(of: "\(parentHostId)::\(selection.parentAgentId ?? "")::\(scopeCtx.effectiveCwd)", initial: true) { _, _ in
            providerRouter = Self.makeProviderRouter(
                store: store,
                hostId: parentHostId.isEmpty ? hostId : parentHostId,
                parentAgentId: selection.parentAgentId,
                cwd: scopeCtx.validCwd ?? scopeCtx.effectiveCwd
            )
        }
    }

    // MARK: - Clean StagePool Retain / Release (Zero `Task.sleep(UInt64.max / 2)`)

    private func syncPinnedStageScope(_ nextScope: OrbitSessionScopeKey?) {
        guard currentlyPinnedScope != nextScope else { return }
        if let old = currentlyPinnedScope {
            store.stagePool.unpin(old, owner: pinOwnerId)
        }
        currentlyPinnedScope = nextScope
        if let next = nextScope {
            let owner = pinOwnerId
            Task { @MainActor in
                await store.hydrateAuxStageStore(scope: next, pinOwner: owner)
            }
        }
    }

    private func releasePinnedStageScope() {
        if let old = currentlyPinnedScope {
            store.stagePool.unpin(old, owner: pinOwnerId)
            currentlyPinnedScope = nil
        }
    }
}

// MARK: - Isolated Provider-Native Subagent Transcript View (Unified OrbitMacStreamConversationSurface)

private struct OrbitProviderNativeSubagentTranscriptView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let parentHostId: String
    let parentAgentId: String
    let subagentId: String
    let cwd: String
    let descriptor: FfiProviderSubagentDescriptor?
    let router: OrbitMacStageActionRouter
    let palette: OrbitPalette

    @State private var providerTurns: [FfiStageTurn] = []
    @State private var providerTurnsRevision: UInt64 = 0
    @State private var isLoadingProviderTurns: Bool = false
    @State private var loadedKey: String = ""
    @State private var stageController = OrbitMacStageConversationController()
    @State private var turnAnchorRegistry = OrbitMacStageTurnAnchorRegistry()

    private var subagentKey: String {
        "\(parentHostId)::\(parentAgentId)::\(subagentId)"
    }

    var body: some View {
        // Observe `auxRevision` (tool/subagent transitions) instead of 30Hz `revision`/`latestSeq`
        // so parent prose streaming never invalidates this view or cancels in-flight poll sleeps.
        let parentScope = OrbitSessionScopeKey(hostId: parentHostId, agentId: parentAgentId)
        let parentStage = store.stagePool.existingStore(for: parentScope)
        let parentAuxRevision = parentStage?.auxRevision ?? 0
        let descriptorStatusRaw = descriptor.map { String(describing: $0.status) } ?? "none"
        let isSubagentRunning = descriptor?.status == .running
        let eventPollTaskId = "prov::\(subagentKey)::\(descriptorStatusRaw)::\(parentAuxRevision)"
        let livePollingTaskId = "prov-live::\(subagentKey)::\(isSubagentRunning)"

        let orderedTurnKeys = providerTurns.map(\.key)
        // O(1) monotonic revision updated strictly on turn mutation instead of rehashing full reply
        // strings inside SwiftUI `body`.
        let contentRevision: UInt64 = (providerTurnsRevision &* 2) &+ (isSubagentRunning ? 1 : 0)

        let turnTopGaps: [CGFloat] = {
            guard !providerTurns.isEmpty else { return [] }
            var gaps: [CGFloat] = []
            gaps.reserveCapacity(providerTurns.count)
            var prevHasFooter: Bool?
            let lastIdx = providerTurns.count - 1
            for (idx, turn) in providerTurns.enumerated() {
                if idx == 0 {
                    gaps.append(0)
                } else {
                    gaps.append(
                        OrbitMacStageLogic.turnTopGapPt(
                            turn: turn,
                            previousHasFooter: prevHasFooter,
                            compactMode: true
                        )
                    )
                }
                guard idx < lastIdx else { break }
                prevHasFooter = OrbitMacStageLogic.turnHasFooter(
                    turn: turn,
                    isTurnActive: false,
                    isLastTurn: false,
                    canFork: false,
                    lifecyclePhase: .settled
                )
            }
            return gaps
        }()

        OrbitMacStreamConversationSurface(
            preferences: preferences,
            controller: stageController,
            scopeKey: "provider-subagent::\(subagentKey)",
            orderedTurnKeys: orderedTurnKeys,
            contentRevision: contentRevision,
            isRunning: isSubagentRunning,
            hasTurns: !providerTurns.isEmpty,
            anchorRegistry: turnAnchorRegistry
        ) {
            let mountedRange = OrbitMacStreamTurnWindowing.mountedIndexRange(
                orderedTurnKeys: orderedTurnKeys,
                visibleWindow: stageController.visibleTurnWindow,
                isNearBottom: stageController.isNearBottom,
                scrollToTurnKey: stageController.scrollToTurnKey
            )
            ForEach(Array(providerTurns.enumerated()), id: \.element.key) { idx, turn in
                let isLast = idx == providerTurns.count - 1
                let topGap = idx < turnTopGaps.count ? turnTopGaps[idx] : 0
                if let collapsed = OrbitMacStreamTurnWindowing.collapsedHeight(
                    forIndex: idx,
                    turnKey: turn.key,
                    isLastTurn: isLast,
                    mountedRange: mountedRange,
                    anchorRegistry: turnAnchorRegistry
                ) {
                    OrbitMacStreamOffscreenTurnPlaceholder(
                        turnKey: turn.key,
                        height: collapsed,
                        topGap: topGap,
                        anchorRegistry: turnAnchorRegistry
                    )
                    .equatable()
                } else {
                    OrbitMacStageTurnCardView(
                        turn: turn,
                        cwd: cwd,
                        density: preferences.density,
                        isTurnActive: isSubagentRunning && isLast,
                        isLastTurn: isLast,
                        isHighlighted: false,
                        canForkWorktree: false,
                        highlightQuery: "",
                        router: router,
                        agentId: parentAgentId,
                        stepDisplayMode: preferences.stepDisplayMode,
                        hasParentAgent: true
                    )
                    .equatable()
                    .background(
                        OrbitMacTurnFrameReporter(
                            turnKey: turn.key,
                            anchorRegistry: turnAnchorRegistry
                        )
                    )
                    .padding(.top, topGap)
                }
            }
        } emptyOverlay: {
            if isLoadingProviderTurns {
                OrbitInspectorStateView(
                    kind: .loading,
                    title: OrbitL10n.tr("Loading subagent transcript…"),
                    palette: palette
                )
            } else {
                OrbitInspectorStateView(
                    kind: .empty,
                    systemImage: "sparkles",
                    title: descriptor?.title ?? subagentId,
                    message: descriptor?.subtitle ?? OrbitL10n.tr("Waiting for delegated subagent turns…"),
                    palette: palette
                )
            }
        } bottomDock: {
            EmptyView()
        }
        .onChange(of: subagentKey) { _, nextKey in
            if nextKey != loadedKey {
                turnAnchorRegistry.removeAll()
                stageController.isNearBottom = true
                stageController.visibleTurnWindow = nil
                stageController.activeVisibleTurnKey = nil
                providerTurns = []
                providerTurnsRevision &+= 1
                isLoadingProviderTurns = true
                loadedKey = nextKey
            }
        }
        .task(id: eventPollTaskId) {
            await fetchProviderSubagentTurns(coalesceBeforeFetch: loadedKey == subagentKey && !providerTurns.isEmpty)
        }
        .task(id: livePollingTaskId) {
            guard isSubagentRunning else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 350_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                guard OrbitMacAppVisibilityState.shared.isVisible else { continue }
                await fetchProviderSubagentTurns(coalesceBeforeFetch: false)
            }
        }
    }

    private func fetchProviderSubagentTurns(coalesceBeforeFetch: Bool) async {
        guard !parentHostId.isEmpty, let core = store.session?.core else {
            providerTurns = []
            isLoadingProviderTurns = false
            return
        }
        let currentKey = subagentKey
        let isFirstLoadForKey = currentKey != loadedKey || providerTurns.isEmpty
        if currentKey != loadedKey {
            providerTurns = []
            loadedKey = currentKey
        }
        if isFirstLoadForKey {
            isLoadingProviderTurns = true
        } else if coalesceBeforeFetch {
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
        }
        let host = parentHostId
        let parent = parentAgentId
        let subId = subagentId
        let fallbackSubtitle = descriptor?.subtitle
        let turns: [FfiStageTurn] = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            core.openProviderSubagentTimeline(hostId: host, parentAgentId: parent, subagentId: subId)
            return core.providerSubagentTurns(
                hostId: host,
                parentAgentId: parent,
                subagentId: subId,
                fallbackPrompt: fallbackSubtitle
            )
        }
        guard !Task.isCancelled, subagentKey == currentKey else { return }
        if providerTurns != turns {
            providerTurns = turns
            providerTurnsRevision &+= 1
        }
        isLoadingProviderTurns = false
    }
}
