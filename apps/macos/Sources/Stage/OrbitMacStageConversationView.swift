import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Observable Stage Viewport Controller (Bridges AppKit Container & Native SwiftUI Stream)

@MainActor
@Observable
final class OrbitMacStageConversationController {
    var isFindOpen: Bool = false
    var findQuery: String = ""
    var effectiveHighlightQuery: String = ""
    var matchingFindTurnKeys: Set<String> = []
    var findFocusNonce: Int = 0
    var findStepNonce: Int = 0
    var findStepDelta: Int = 1
    var activeFindMatchIndex: Int = 0
    var scrollToTurnKey: String? = nil
    var scrollToTurnNonce: Int = 0
    var scrollToBottomNonce: Int = 0
    var isNearBottom: Bool = true
    var activeVisibleTurnKey: String? = nil
    var visibleTurnRange: ClosedRange<Int>? = nil
    var highlightedTurnKey: String? = nil
    var bottomDockInset: CGFloat = 140
    var overviewReserveWidth: CGFloat = 0

    func openFindBar() {
        isFindOpen = true
        findFocusNonce &+= 1
    }

    func closeFindBar() {
        isFindOpen = false
        findQuery = ""
        effectiveHighlightQuery = ""
        matchingFindTurnKeys = []
        activeFindMatchIndex = 0
        highlightedTurnKey = nil
    }

    func requestStepFindMatch(delta: Int) {
        if !isFindOpen {
            openFindBar()
            return
        }
        findStepDelta = delta >= 0 ? 1 : -1
        findStepNonce &+= 1
    }

    func requestScrollToTurn(_ turnKey: String, highlight: Bool = false) {
        scrollToTurnKey = turnKey
        scrollToTurnNonce &+= 1
        if highlight {
            highlightedTurnKey = turnKey
        } else if highlightedTurnKey != nil {
            highlightedTurnKey = nil
        }
    }

    func requestScrollToBottom() {
        isNearBottom = true
        scrollToBottomNonce &+= 1
    }
}

@MainActor
@Observable
private final class OrbitStageRewindSheetState {
    var request: (hostId: String, agentId: String, seq: UInt64, promptText: String)? = nil
}

// MARK: - Reusable Native macOS Conversation Stream View (Main Stage + Subagent/Peer Parity)

struct OrbitMacStageConversationView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var controller: OrbitMacStageConversationController
    let explicitScope: OrbitSessionScopeKey?
    let compactMode: Bool
    let mountsInlineDecisionsDeck: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var rewindState: OrbitStageRewindSheetState
    @State private var actionRouter: OrbitMacStageActionRouter
    @State private var clearHighlightTask: Task<Void, Never>? = nil
    @State private var turnAnchorRegistry = OrbitMacStageTurnAnchorRegistry()
    @State private var isPaginatingJump: Bool = false

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        controller: OrbitMacStageConversationController,
        explicitScope: OrbitSessionScopeKey? = nil,
        compactMode: Bool = false,
        mountsInlineDecisionsDeck: Bool = false
    ) {
        self.store = store
        self.preferences = preferences
        self.controller = controller
        self.explicitScope = explicitScope
        self.compactMode = compactMode
        self.mountsInlineDecisionsDeck = mountsInlineDecisionsDeck

        let rewindBox = OrbitStageRewindSheetState()
        _rewindState = State(initialValue: rewindBox)
        _actionRouter = State(initialValue: OrbitMacStageActionRouter(
            onOpenFile: { [weak store, explicitScope] path in
                let resolvedCwd = explicitScope.flatMap { sc in
                    store?.resolvedConversationCwd(hostId: sc.hostId, agentId: sc.agentId)
                }
                store?.openStageLink(path, in: explicitScope, cwd: resolvedCwd)
            },
            onOpenDiff: { [weak store, explicitScope] path in
                store?.openInspectorTab(
                    .review,
                    targetId: path.isEmpty ? nil : path,
                    explicitHostId: explicitScope?.hostId,
                    in: store?.activeInspectorScope ?? explicitScope
                )
            },
            onOpenSubagent: { [weak store, explicitScope] childAgentId, title in
                guard let store, !childAgentId.isEmpty else { return }
                if let explicitScope, !explicitScope.hostId.isEmpty, !childAgentId.contains("::") {
                    let targetId = (explicitScope.hostId != store.activeInspectorScope?.hostId)
                        ? "\(explicitScope.hostId)::\(childAgentId)"
                        : childAgentId
                    store.openInspectorTab(
                        .subagent,
                        title: title.isEmpty ? OrbitL10n.tr("Subagent") : title,
                        targetId: targetId,
                        parentAgentId: explicitScope.agentId,
                        explicitHostId: explicitScope.hostId
                    )
                } else {
                    store.openSubagentFromStage(childAgentId: childAgentId, title: title)
                }
            },
            onOpenLink: { [weak store, explicitScope] target in
                let resolvedCwd = explicitScope.flatMap { sc in
                    store?.resolvedConversationCwd(hostId: sc.hostId, agentId: sc.agentId)
                }
                store?.openStageLink(target, in: explicitScope, cwd: resolvedCwd)
            },
            onOpenMedia: { [weak store] pathOrUrl, alt, mediaKind in
                store?.openMediaPreview(pathOrUrl: pathOrUrl, alt: alt, mediaKind: mediaKind)
            },
            onResolveMediaURL: { [weak store] pathOrUrl in
                await store?.resolveMediaURLAsync(pathOrUrl: pathOrUrl)
            },
            onSelectSourceSession: { [weak store] hostId, agentId in
                store?.selectSession(hostId: hostId, agentId: agentId)
            },
            onRequestRewind: compactMode ? nil : { [weak store, weak rewindBox, explicitScope] seq, promptText in
                guard let store, let rewindBox,
                      let scope = explicitScope ?? store.activeScope else { return }
                rewindBox.request = (scope.hostId, scope.agentId, seq, promptText)
            },
            onRequestFork: compactMode ? nil : { [weak store] upToSeq, worktree in
                store?.forkActiveSession(upToSeq: upToSeq, worktree: worktree)
            },
            store: store,
            explicitScope: explicitScope,
            onOpenArtifact: { [weak store, explicitScope] directive in
                guard let store else { return }
                Self.openInlineArtifact(directive, in: store, explicitScope: explicitScope)
            },
            onAskSideQuestion: compactMode ? nil : { [weak store] prompt in
                store?.openInspectorTab(.sideQuestion, title: OrbitL10n.tr("Side Question"))
                store?.askSideQuestion(prompt)
            },
            onResolvePermissionCheckpoint: { [weak store] targetHostId, childAgentId, reqId, decision in
                guard let store else { return false }
                return await store.resolvePermissionForScope(
                    hostId: targetHostId,
                    agentId: childAgentId,
                    requestId: reqId,
                    decision: decision
                )
            }
        ))
    }

    private var effectiveScope: OrbitSessionScopeKey? {
        explicitScope ?? store.activeScope
    }

    /// Main Stage reads the dedicated `store.activeStageStore` reference so opening/evicting
    /// background or subagent stores in `stagePool.storesByScope` never invalidates Main Stage.
    /// Explicit-scope panes use untracked lookup once the store exists to avoid coarse pool invalidations.
    private var stageStore: OrbitStageStore? {
        if let explicitScope {
            return store.stagePool.existingStoreUntracked(for: explicitScope)
                ?? store.stagePool.existingStore(for: explicitScope)
        }
        return store.activeStageStore
    }

    private var turns: [FfiStageTurn] {
        stageStore?.turns ?? []
    }

    private var effectiveAgent: FfiAgentCard? {
        stageStore?.agentCard
    }

    private var effectiveCwd: String {
        if let cwd = effectiveAgent?.cwd, !cwd.isEmpty {
            return cwd
        }
        return store.activeCwd
    }

    private var effectiveGitBranch: String? {
        if let scope = effectiveScope, !effectiveCwd.isEmpty, effectiveCwd != "~" {
            let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: scope.hostId, cwd: effectiveCwd)
            let staged = store.workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? false
            let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                hostId: scope.hostId,
                cwd: effectiveCwd,
                staged: staged
            )
            if let branch = store.workbench.gitReviewByModeKey[modeKey]?.branch, !branch.isEmpty {
                return branch
            }
        }
        if let branch = effectiveAgent?.worktreeBranch, !branch.isEmpty {
            return branch
        }
        return explicitScope == nil ? store.activeBranch : nil
    }

    private var isForegroundRunning: Bool {
        effectiveAgent?.isForegroundRunning ?? false
    }

    private var canForkWorktree: Bool {
        if store.activeRepoIsGit {
            return true
        }
        if let branch = effectiveAgent?.worktreeBranch, !branch.isEmpty {
            return true
        }
        return false
    }

    private var shouldMountInlineDecisions: Bool {
        compactMode || mountsInlineDecisionsDeck
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let density = preferences.density
        let maxColumnWidth = compactMode ? 680.0 : density.stageMaxReadingWidth
        let trailingReserve = compactMode ? 0.0 : controller.overviewReserveWidth
        let horizontalInset: CGFloat = compactMode ? 14 : 34
        let scopeKey = effectiveScope?.storageKey ?? "__none__"
        let stageRevision = stageStore?.revision ?? 0
        let latestSeq = stageStore?.latestSeq ?? 0
        let oldestLoadedSeq = stageStore?.oldestLoadedSeq ?? 0
        let prependVersion = stageStore?.prependCommitVersion ?? 0
        let currentTurns = turns
        let lastTurnKey = currentTurns.last?.key
        let orderedTurnKeys = stageStore?.cachedOrderedTurnKeys ?? currentTurns.map(\.key)
        let activeHighlightQuery = controller.effectiveHighlightQuery
        let matchingFindKeys = controller.matchingFindTurnKeys
        let agentId = effectiveScope?.agentId ?? ""
        let isPersonalAgent = effectiveAgent?.isPersonalRouter ?? store.isActiveSessionPersonalRouter
        let hasParentAgent = (effectiveAgent?.parentAgentId?.isEmpty == false)
        let stageInsights = stageStore?.insights
        let hasPlanSteps = !(stageInsights?.planSteps.isEmpty ?? true)
        let stageSubagents = stageInsights?.subagents ?? []
        let isWaitingOnlyOnBackgroundTasks = (effectiveAgent?.isBackgroundWaiting == true) && !isForegroundRunning
        let foregroundPhase = effectiveAgent?.foregroundPhase
        let shouldWindowTurns = !compactMode && currentTurns.count > 48
        let mountedWindowRange: ClosedRange<Int>? = {
            guard shouldWindowTurns, let vis = controller.visibleTurnRange else { return nil }
            let lo = max(0, vis.lowerBound - 12)
            let hi = min(currentTurns.count - 1, vis.upperBound + 12)
            return lo <= hi ? (lo...hi) : nil
        }()
        let anyMountedTurnNeedsLiveSubagents: Bool = currentTurns.enumerated().contains { idx, turn in
            let isHighlighted = controller.highlightedTurnKey == turn.key
            let isJumpTarget = controller.scrollToTurnKey == turn.key
            let inWindow = Self.isTurnWithinMountedWindow(
                index: idx,
                totalCount: currentTurns.count,
                shouldWindowTurns: shouldWindowTurns,
                isNearBottom: controller.isNearBottom,
                mountedWindowRange: mountedWindowRange,
                isHighlighted: isHighlighted,
                isJumpTarget: isJumpTarget
            )
            let knownHeight = shouldWindowTurns ? turnAnchorRegistry.frame(for: turn.key)?.height : nil
            let collapsed = !inWindow && (knownHeight ?? 0) > 1.0
            guard !collapsed else { return false }
            return stageStore?.turnNeedsLiveSubagents(for: turn.key) ?? Self.turnNeedsLiveSubagents(turn)
        }
        // Compute depth-8 subagent collection at most ONCE per parent render (and register ZERO
        // `@Observable` dependencies on `store.fleet` when no mounted turn uses `wait_agents`/peer tools).
        let sharedLiveSubagents: [OrbitOverviewSubagentItem] = {
            guard anyMountedTurnNeedsLiveSubagents, let scope = effectiveScope else { return [] }
            let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
            return OrbitMacStageOverviewLogic.collectSubagents(
                hostId: scope.hostId,
                parentAgentId: scope.agentId,
                hostDetailsById: store.fleet.hostDetailsById,
                hostsById: hostsById,
                insightsSubagents: stageSubagents,
                archivedProviderSubagentKeys: store.ui.archivedProviderSubagentKeys,
                backgroundTasks: stageInsights?.backgroundTasks ?? []
            )
        }()

        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                palette.canvas
                    .ignoresSafeArea()

                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
                            OrbitMacScrollViewObserver(
                                scopeKey: scopeKey,
                                turnsCount: currentTurns.count,
                                contentRevision: stageRevision,
                                latestSeq: latestSeq,
                                oldestLoadedSeq: oldestLoadedSeq,
                                prependCommitVersion: prependVersion,
                                canPaginateTop: !compactMode
                                    && (stageStore?.effectiveHasOlderHistory ?? false)
                                    && !(stageStore?.isLoadingOlderTurns ?? false),
                                isLoadingOlderTurns: stageStore?.isLoadingOlderTurns ?? false,
                                scrollToBottomNonce: controller.scrollToBottomNonce,
                                scrollToTurnKey: controller.scrollToTurnKey,
                                scrollToTurnNonce: controller.scrollToTurnNonce,
                                orderedTurnKeys: orderedTurnKeys,
                                anchorRegistry: turnAnchorRegistry,
                                onNearBottomChanged: { nearBottom in
                                    if controller.isNearBottom != nearBottom {
                                        controller.isNearBottom = nearBottom
                                    }
                                },
                                onActiveTurnChanged: { activeKey in
                                    if controller.activeVisibleTurnKey != activeKey {
                                        controller.activeVisibleTurnKey = activeKey
                                    }
                                },
                                onVisibleTurnRangeChanged: { nextRange in
                                    if controller.visibleTurnRange != nextRange {
                                        controller.visibleTurnRange = nextRange
                                    }
                                },
                                onFallbackScrollToTurn: { key in
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        proxy.scrollTo(key, anchor: .top)
                                    }
                                },
                                onReachedTop: {
                                    guard !compactMode,
                                          let stageStore,
                                          stageStore.effectiveHasOlderHistory,
                                          !stageStore.isLoadingOlderTurns else { return }
                                    store.loadOlderTurnsForActiveStage()
                                }
                            )
                            .frame(height: 0)

                            // Deterministic VStack with exact-height viewport windowing (>48 turns):
                            // zero LazyVStack height-estimation jitter, zero scroll bounce, pixel-exact
                            // prepend compensation, and O(1) versioned Equatable skipping for historical turns.
                            VStack(alignment: .leading, spacing: compactMode ? 18 : 26) {
                                if !compactMode && isPersonalAgent {
                                    OrbitPersonalAgentAwayBanner(
                                        store: store,
                                        preferences: preferences
                                    )
                                }

                                if !compactMode,
                                   let scope = effectiveScope,
                                   let sourceId = effectiveAgent?.forkedFromAgentId,
                                   !sourceId.isEmpty {
                                    OrbitMacStageForkedFromContainer(
                                        store: store,
                                        hostId: scope.hostId,
                                        sourceId: sourceId
                                    )
                                }

                                ForEach(Array(currentTurns.enumerated()), id: \.element.key) { idx, turn in
                                    let isLast = turn.key == lastTurnKey
                                    let isActive = isLast && isForegroundRunning
                                    let isHighlighted = controller.highlightedTurnKey == turn.key
                                    let isJumpTarget = controller.scrollToTurnKey == turn.key
                                    let knownHeight = shouldWindowTurns ? turnAnchorRegistry.frame(for: turn.key)?.height : nil
                                    let isWithinMountedWindow = Self.isTurnWithinMountedWindow(
                                        index: idx,
                                        totalCount: currentTurns.count,
                                        shouldWindowTurns: shouldWindowTurns,
                                        isNearBottom: controller.isNearBottom,
                                        mountedWindowRange: mountedWindowRange,
                                        isHighlighted: isHighlighted,
                                        isJumpTarget: isJumpTarget
                                    )
                                    let shouldCollapseOffscreen = !isWithinMountedWindow && (knownHeight ?? 0) > 1.0
                                    let turnHighlightQuery = (!activeHighlightQuery.isEmpty && matchingFindKeys.contains(turn.key))
                                        ? activeHighlightQuery
                                        : ""
                                    let needsLiveSubagents = stageStore?.turnNeedsLiveSubagents(for: turn.key)
                                        ?? Self.turnNeedsLiveSubagents(turn)
                                    let turnVersion = stageStore?.turnVersion(for: turn.key) ?? 0

                                    Group {
                                        if shouldCollapseOffscreen, let measuredHeight = knownHeight {
                                            Color.clear
                                                .frame(maxWidth: .infinity)
                                                .frame(height: measuredHeight)
                                        } else {
                                            OrbitMacStageUnifiedTurnRow(
                                                turn: turn,
                                                turnVersion: turnVersion,
                                                cwd: effectiveCwd,
                                                density: density,
                                                isTurnActive: isActive,
                                                isLastTurn: isLast,
                                                isHighlighted: isHighlighted,
                                                canForkWorktree: canForkWorktree,
                                                highlightQuery: turnHighlightQuery,
                                                router: actionRouter,
                                                agentId: agentId,
                                                stepDisplayMode: preferences.stepDisplayMode,
                                                isPersonalAgent: isPersonalAgent,
                                                hasParentAgent: hasParentAgent,
                                                hasPlanSteps: hasPlanSteps,
                                                isWaitingOnlyOnBackgroundTasks: isLast && isWaitingOnlyOnBackgroundTasks,
                                                foregroundPhase: isActive ? foregroundPhase : nil,
                                                liveSubagents: needsLiveSubagents ? sharedLiveSubagents : [],
                                                subagentEntries: stageSubagents
                                            )
                                            .equatable()
                                        }
                                    }
                                    .background(
                                        OrbitMacTurnFrameReporter(
                                            turnKey: turn.key,
                                            anchorRegistry: turnAnchorRegistry
                                        )
                                    )
                                }

                                if !compactMode, let scope = effectiveScope, let stageStore {
                                    OrbitMacStageActivityWaveContainer(
                                        store: store,
                                        preferences: preferences,
                                        scope: scope,
                                        stageStore: stageStore,
                                        isForegroundRunning: isForegroundRunning
                                    )
                                }
                            }
                            .id(scopeKey)
                            .frame(maxWidth: maxColumnWidth, alignment: .leading)
                            .frame(maxWidth: .infinity)
                            .padding(.leading, horizontalInset)
                            .padding(.trailing, horizontalInset + trailingReserve)
                            .padding(.top, compactMode ? 14 : 20)

                            // Isolated bottom-dock clearance spacer so Composer height changes or
                            // autocomplete popups NEVER invalidate the turn list above.
                            OrbitMacStageBottomSpacer(controller: controller, compactMode: compactMode)
                        }
                        .coordinateSpace(name: OrbitMacTurnFrameReporter.coordinateSpaceName)
                    }
                    .onChange(of: controller.scrollToTurnNonce) { _, _ in
                        guard let key = controller.scrollToTurnKey else { return }
                        if let unloadedSeq = OrbitStageOutlineBuilder.parseUnloadedSeqJumpToken(key),
                           let scope = effectiveScope {
                            store.ui.requestJump(
                                hostId: scope.hostId,
                                agentId: scope.agentId,
                                seq: unloadedSeq,
                                highlight: false
                            )
                            return
                        }
                        controller.activeVisibleTurnKey = key
                        if controller.highlightedTurnKey == key {
                            scheduleHighlightFadeIfNeeded(for: key)
                        }
                    }
                    .onAppear {
                        actionRouter.explicitScope = effectiveScope
                        actionRouter.explicitCwd = effectiveCwd
                    }
                    .onChange(of: scopeKey) { _, _ in
                        actionRouter.explicitScope = effectiveScope
                        actionRouter.explicitCwd = effectiveCwd
                        turnAnchorRegistry.removeAll()
                        controller.isNearBottom = true
                        controller.visibleTurnRange = nil
                        controller.activeVisibleTurnKey = currentTurns.last?.key
                        isPaginatingJump = false
                    }
                    .onChange(of: effectiveCwd) { _, nextCwd in
                        actionRouter.explicitCwd = nextCwd
                    }
                    .onChange(of: currentTurns.isEmpty) { _, isEmpty in
                        if !isEmpty, let scope = effectiveScope {
                            store.ui.rewoundToZeroScopes.remove(scope.storageKey)
                        }
                    }
                    .onChange(of: store.stageScrollToBottomNonce) { _, _ in
                        if !compactMode {
                            controller.requestScrollToBottom()
                        }
                    }
                }

                // 24pt bottom fade mask above floating Composer dock (no top fade bar under transparent titlebar).
                if !compactMode && !currentTurns.isEmpty {
                    OrbitMacStageBottomFadeMaskOverlay(controller: controller, canvasColor: palette.canvas)
                }

                // Rewound-to-zero dedicated empty state when user rewound all turns back to beginning.
                if let scope = effectiveScope, currentTurns.isEmpty {
                    OrbitMacStageRewoundEmptyOverlay(
                        store: store,
                        scopeKey: scope.storageKey,
                        cwd: effectiveCwd,
                        gitBranch: effectiveGitBranch,
                        trailingReserve: trailingReserve,
                        palette: palette
                    )
                }

                // 5-second slow-hydration retry banner.
                if let scope = effectiveScope {
                    OrbitMacStageSlowHydrationOverlay(
                        store: store,
                        stageStore: stageStore,
                        scopeKey: scope.storageKey,
                        hasKnownHistory: (effectiveAgent?.latestSeq ?? 0) > 0,
                        hasTurns: !currentTurns.isEmpty,
                        trailingReserve: trailingReserve
                    )
                }

                // Isolated top pagination / deep-link jump status pill.
                if let stageStore {
                    OrbitMacStageTopPaginationOverlay(
                        stageStore: stageStore,
                        controller: controller,
                        isPaginatingJump: isPaginatingJump,
                        compactMode: compactMode
                    )
                }

                if !compactMode {
                    OrbitMacStageFindOverlay(
                        store: store,
                        controller: controller,
                        stageStore: stageStore,
                        scope: effectiveScope
                    )

                    OrbitMacStageJumpToLatestOverlay(
                        controller: controller,
                        stageStore: stageStore
                    )

                    // Stage-wide drag-and-drop file attachment overlay.
                    OrbitMacStageFileDropOverlay(
                        store: store,
                        trailingReserve: trailingReserve
                    )
                }
            }
            .overlay(alignment: .bottom) {
                // Bottom floating Stage status dock (Live Stall Banner + Failover Dock + optional Inline Decisions),
                // sized strictly to its intrinsic height so it never intercepts clicks/scroll above the dock.
                if !compactMode, let scope = effectiveScope {
                    OrbitMacStageFloatingDockOverlay(
                        store: store,
                        preferences: preferences,
                        controller: controller,
                        stageStore: stageStore,
                        scope: scope,
                        maxColumnWidth: maxColumnWidth,
                        horizontalInset: horizontalInset,
                        trailingReserve: trailingReserve,
                        includePendingDecisions: mountsInlineDecisionsDeck
                    )
                }
            }
            .onDrop(
                of: [UTType.fileURL, UTType.image],
                isTargeted: Binding(
                    get: { !compactMode && store.ui.isStageFileDropTargeted },
                    set: { next in
                        guard !compactMode else { return }
                        if store.ui.isStageFileDropTargeted != next {
                            store.ui.isStageFileDropTargeted = next
                        }
                    }
                )
            ) { providers in
                guard !compactMode else { return false }
                return handleStageFileDrop(providers: providers)
            }

            // Compact mode (Subagent / Peer panes): dock Failover + Pending Decisions + Live Stall
            // cleanly beneath the viewport (collapses to 0pt whenever inactive).
            if compactMode, let scope = effectiveScope {
                OrbitMacStageCompactDecisionFooter(
                    store: store,
                    preferences: preferences,
                    stageStore: stageStore,
                    scope: scope
                )
            }
        }
        .environment(\.orbitPalette, palette)
        .overlay {
            if !compactMode {
                OrbitMacRewindSheetPresenter(
                    store: store,
                    rewindState: rewindState
                )
            }
        }
        .task(id: deepLinkJumpTaskId) {
            await handlePendingJumpIfNeeded()
        }
        .onDisappear {
            clearHighlightTask?.cancel()
            if !compactMode && store.ui.isStageFileDropTargeted {
                store.ui.isStageFileDropTargeted = false
            }
        }
    }

    private var deepLinkJumpTaskId: String {
        guard !compactMode,
              let target = store.ui.pendingJumpTarget,
              let scope = effectiveScope,
              target.hostId == scope.hostId,
              target.agentId == scope.agentId else {
            return ""
        }
        return "\(target.hostId)::\(target.agentId)::\(target.targetSeq)::\(target.nonce)"
    }

    private func handlePendingJumpIfNeeded() async {
        guard !compactMode,
              let target = store.ui.pendingJumpTarget,
              let scope = effectiveScope,
              target.hostId == scope.hostId,
              target.agentId == scope.agentId,
              let stageStore else {
            return
        }
        var didPaginate = false
        if Self.resolveExactTurnKey(forSeq: target.targetSeq, in: stageStore.turns) == nil,
           let core = store.session?.core {
            isPaginatingJump = true
            defer { isPaginatingJump = false }
            didPaginate = await stageStore.paginateUntilSeqLoaded(
                targetSeq: target.targetSeq,
                maxPages: 30,
                core: core
            )
            guard !Task.isCancelled else { return }
        }

        if didPaginate {
            // Deterministically yield to the next MainActor layout pass so newly prepended turn anchors commit.
            await Self.yieldForNextLayoutPass()
            guard !Task.isCancelled else { return }
        }

        if let matchKey = Self.resolveTurnKey(forSeq: target.targetSeq, in: stageStore.turns) {
            controller.requestScrollToTurn(matchKey, highlight: target.highlight)
        }
        store.ui.clearPendingJump(matching: target.nonce)
    }

    @MainActor
    fileprivate static func yieldForNextLayoutPass() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private static func isTurnWithinMountedWindow(
        index: Int,
        totalCount: Int,
        shouldWindowTurns: Bool,
        isNearBottom: Bool,
        mountedWindowRange: ClosedRange<Int>?,
        isHighlighted: Bool,
        isJumpTarget: Bool
    ) -> Bool {
        guard shouldWindowTurns else { return true }
        if isHighlighted || isJumpTarget {
            return true
        }
        // Only force-keep the bottom 6 turns mounted while near bottom (or before initial range report).
        // When the user scrolls up into history (`!isNearBottom`), offscreen bottom turns collapse to
        // exact-height spacers so 30Hz background streaming incurs 0% offscreen layout cost.
        if (isNearBottom || mountedWindowRange == nil) && index >= totalCount - 6 {
            return true
        }
        guard let mountedWindowRange else { return true }
        return mountedWindowRange.contains(index)
    }

    private static func openInlineArtifact(
        _ directive: OrbitParsedInlineArtifactDirective,
        in store: OrbitMacAppStore,
        explicitScope: OrbitSessionScopeKey? = nil
    ) {
        if let uri = directive.resourceUri?.trimmingCharacters(in: .whitespacesAndNewlines),
           !uri.isEmpty,
           OrbitMacAppStore.isAllowedDirectRemoteMediaURL(uri) != nil {
            let resolvedCwd = explicitScope.flatMap { sc in
                store.resolvedConversationCwd(hostId: sc.hostId, agentId: sc.agentId)
            }
            store.openStageLink(uri, in: explicitScope, cwd: resolvedCwd)
            return
        }
        store.openInspectorTab(
            .artifacts,
            title: directive.title ?? OrbitL10n.tr("Artifacts"),
            targetId: directive.id ?? directive.resourceUri,
            explicitHostId: explicitScope?.hostId,
            in: store.activeInspectorScope ?? explicitScope
        )
    }

    private func handleStageFileDrop(providers: [NSItemProvider]) -> Bool {
        guard !providers.isEmpty else { return false }
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        let imageOnlyProviders = providers.filter {
            !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                && $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
        guard !fileProviders.isEmpty || !imageOnlyProviders.isEmpty else { return false }

        Task { @MainActor in
            var droppedURLs: [URL] = []
            for provider in fileProviders {
                if let url = await Self.loadDroppedFileURL(from: provider) {
                    droppedURLs.append(url)
                }
            }
            if !droppedURLs.isEmpty {
                store.stageDroppedFilesSmart(droppedURLs)
            }

            for (idx, provider) in imageOnlyProviders.enumerated() {
                if let pngData = await Self.loadDroppedImagePngData(from: provider) {
                    let filename = imageOnlyProviders.count == 1
                        ? "dropped-image.png"
                        : "dropped-image-\(idx + 1).png"
                    store.stageClipboardImageAttachment(pngData: pngData, filename: filename)
                }
            }
            store.ui.isStageFileDropTargeted = false
        }
        return true
    }

    private static func loadDroppedFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data,
                          let raw = String(data: data, encoding: .utf8),
                          let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    continuation.resume(returning: url)
                } else if let str = item as? String,
                          let url = URL(string: str.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func loadDroppedImagePngData(from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                guard let data,
                      let image = NSImage(data: data),
                      let tiff = image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: png)
            }
        }
    }

    private static func turnNeedsLiveSubagents(_ turn: FfiStageTurn) -> Bool {
        for seg in OrbitMacStageLogic.resolvedSegments(for: turn) {
            if case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _) = seg {
                for item in items {
                    if case let .toolCall(_, _, _, _, _, .generic(toolName, argumentsJson), _, _, _) = item {
                        if OrbitStageParityLogic.parseWaitAgentsToolCall(
                            toolName: toolName,
                            argumentsJson: argumentsJson
                        ) != nil || OrbitStageParityLogic.classifyGenericSubagentTool(toolName) == .message {
                            return true
                        }
                    }
                }
            }
        }
        return false
    }

    private static func seqSpan(of turn: FfiStageTurn) -> (minSeq: UInt64, maxSeq: UInt64, allSeqs: Set<UInt64>) {
        var seqs: Set<UInt64> = []
        if turn.anchorSeq > 0 { seqs.insert(turn.anchorSeq) }
        if let forkSeq = turn.forkUpToSeq, forkSeq > 0 { seqs.insert(forkSeq) }

        func absorb(_ item: FfiTimelineItem) {
            switch item {
            case let .userPrompt(seq, _, _, _, _, _, _, _, _),
                 let .assistantThinking(seq, _, _, _, _),
                 let .assistantMessage(seq, _, _, _, _, _),
                 let .toolCall(seq, _, _, _, _, _, _, _, _),
                 let .permissionRequest(seq, _, _, _, _, _, _, _, _, _, _),
                 let .questionRequest(seq, _, _, _, _),
                 let .notice(seq, _, _, _, _),
                 let .agentMessage(seq, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
                if seq > 0 { seqs.insert(seq) }
            }
        }

        if let prompt = turn.userPrompt { absorb(prompt) }
        if let agentMsg = turn.agentMessage { absorb(agentMsg) }
        for seg in OrbitMacStageLogic.resolvedSegments(for: turn) {
            switch seg {
            case let .assistantMessage(_, item),
                 let .notice(_, item),
                 let .agentMessage(_, item):
                absorb(item)
            case let .stepGroup(_, firstSeq, items, _, _, _, _, _, _, _, _, _):
                if firstSeq > 0 { seqs.insert(firstSeq) }
                for item in items { absorb(item) }
            case .compaction, .wakeup:
                break
            }
        }

        let minSeq = seqs.min() ?? turn.anchorSeq
        let maxSeq = seqs.max() ?? turn.anchorSeq
        return (minSeq, maxSeq, seqs)
    }

    /// Returns the turn key ONLY when `targetSeq` strictly falls within a loaded turn's sequence span.
    static func resolveExactTurnKey(forSeq targetSeq: UInt64, in turns: [FfiStageTurn]) -> String? {
        guard targetSeq > 0, !turns.isEmpty else { return nil }
        for turn in turns {
            if turn.anchorSeq == targetSeq {
                return turn.key
            }
            let span = seqSpan(of: turn)
            if span.allSeqs.contains(targetSeq) || (span.minSeq > 0 && targetSeq >= span.minSeq && targetSeq <= span.maxSeq) {
                return turn.key
            }
        }
        return nil
    }

    /// Resolves the best loaded turn key for `targetSeq`, falling back to the closest preceding turn.
    static func resolveTurnKey(forSeq targetSeq: UInt64, in turns: [FfiStageTurn]) -> String? {
        guard !turns.isEmpty else { return nil }
        if let exact = resolveExactTurnKey(forSeq: targetSeq, in: turns) {
            return exact
        }
        var bestKey: String? = nil
        var bestAnchor: UInt64 = 0
        for turn in turns where turn.anchorSeq > 0 && turn.anchorSeq <= targetSeq {
            if turn.anchorSeq >= bestAnchor {
                bestAnchor = turn.anchorSeq
                bestKey = turn.key
            }
        }
        return bestKey ?? turns.first?.key
    }

    private func scheduleHighlightFadeIfNeeded(for turnKey: String) {
        guard !controller.isFindOpen else { return }
        clearHighlightTask?.cancel()
        clearHighlightTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if !Task.isCancelled && controller.highlightedTurnKey == turnKey && !controller.isFindOpen {
                controller.highlightedTurnKey = nil
            }
        }
    }
}

// MARK: - Isolated Stage Subviews & Overlays (Decouple Root Turn List from Volatile State)

private struct OrbitMacStageBottomSpacer: View {
    @Bindable var controller: OrbitMacStageConversationController
    let compactMode: Bool

    var body: some View {
        let bottomInset: CGFloat = compactMode ? 24 : max(124, controller.bottomDockInset + 16)
        Color.clear
            .frame(height: bottomInset)
    }
}

private struct OrbitMacStageForkedFromContainer: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String
    let sourceId: String

    var body: some View {
        let parentAgent = store.fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == sourceId })
        let title = parentAgent?.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (parentAgent?.title ?? sourceId)
            : (sourceId.count > 14 ? String(sourceId.prefix(12)) + "…" : sourceId)
        let canJump = parentAgent != nil && parentAgent?.archivedAtRfc3339 == nil
        OrbitMacForkedFromBanner(
            parentTitle: title,
            canJump: canJump,
            onJump: { store.selectSession(hostId: hostId, agentId: sourceId) }
        )
    }
}

/// Unified turn wrapper preserving 100% SwiftUI structural identity (`@State`) and short-circuiting
/// unchanged historical turns in O(1) via `turnVersion` `.equatable()` right at the `ForEach` boundary.
private struct OrbitMacStageUnifiedTurnRow: View, Equatable {
    let turn: FfiStageTurn
    let turnVersion: UInt64
    let cwd: String
    let density: OrbitPlatformDensity
    let isTurnActive: Bool
    let isLastTurn: Bool
    let isHighlighted: Bool
    let canForkWorktree: Bool
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    let agentId: String
    let stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode
    let isPersonalAgent: Bool
    let hasParentAgent: Bool
    let hasPlanSteps: Bool
    let isWaitingOnlyOnBackgroundTasks: Bool
    let foregroundPhase: FfiForegroundTurnPhase?
    let liveSubagents: [OrbitOverviewSubagentItem]
    let subagentEntries: [FfiSessionSubagentEntry]

    static func == (lhs: OrbitMacStageUnifiedTurnRow, rhs: OrbitMacStageUnifiedTurnRow) -> Bool {
        guard lhs.router === rhs.router
            && lhs.isTurnActive == rhs.isTurnActive
            && lhs.isLastTurn == rhs.isLastTurn
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.canForkWorktree == rhs.canForkWorktree
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.cwd == rhs.cwd
            && lhs.density == rhs.density
            && lhs.agentId == rhs.agentId
            && lhs.stepDisplayMode == rhs.stepDisplayMode
            && lhs.isPersonalAgent == rhs.isPersonalAgent
            && lhs.hasParentAgent == rhs.hasParentAgent
            && lhs.hasPlanSteps == rhs.hasPlanSteps
            && lhs.isWaitingOnlyOnBackgroundTasks == rhs.isWaitingOnlyOnBackgroundTasks
            && lhs.foregroundPhase == rhs.foregroundPhase
            && lhs.liveSubagents == rhs.liveSubagents
            && lhs.subagentEntries == rhs.subagentEntries else {
            return false
        }
        if lhs.turnVersion > 0 && rhs.turnVersion > 0 {
            return lhs.turnVersion == rhs.turnVersion && lhs.turn.key == rhs.turn.key
        }
        return lhs.turn == rhs.turn
    }

    var body: some View {
        OrbitMacStageTurnCardView(
            turn: turn,
            turnVersion: turnVersion,
            cwd: cwd,
            density: density,
            isTurnActive: isTurnActive,
            isLastTurn: isLastTurn,
            isHighlighted: isHighlighted,
            canForkWorktree: canForkWorktree,
            highlightQuery: highlightQuery,
            router: router,
            agentId: agentId,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgent: isPersonalAgent,
            hasParentAgent: hasParentAgent,
            hasPlanSteps: hasPlanSteps,
            isWaitingOnlyOnBackgroundTasks: isWaitingOnlyOnBackgroundTasks,
            foregroundPhase: foregroundPhase,
            liveSubagents: liveSubagents,
            subagentEntries: subagentEntries
        )
        .equatable()
    }
}

private struct OrbitMacStageActivityWaveContainer: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let scope: OrbitSessionScopeKey
    @Bindable var stageStore: OrbitStageStore
    let isForegroundRunning: Bool

    var body: some View {
        // O(1) short-circuit while foreground is running and fleet has 0 pending approvals:
        // avoids building `hostsById` and running 8-level subagent tree traversal on every tick.
        if isForegroundRunning && store.fleet.totalPendingApprovals == 0 {
            EmptyView()
        } else {
            let hostDetail = store.fleet.hostDetailsById[scope.hostId]
            let insights = stageStore.insights
            let hostsById = Dictionary(uniqueKeysWithValues: store.fleet.hosts.map { ($0.hostId, $0) })
            let subagents = OrbitMacStageOverviewLogic.collectSubagents(
                hostId: scope.hostId,
                parentAgentId: scope.agentId,
                hostDetailsById: store.fleet.hostDetailsById,
                hostsById: hostsById,
                insightsSubagents: insights?.subagents ?? [],
                archivedProviderSubagentKeys: store.ui.archivedProviderSubagentKeys,
                backgroundTasks: insights?.backgroundTasks ?? []
            )
            let armedTimers = OrbitMacStageOverviewLogic.armedTimers(for: scope.agentId, in: hostDetail)
            let activeGoal = OrbitMacStageOverviewLogic.activeGoal(for: scope.agentId, in: hostDetail)

            if let wave = OrbitMacStageOverviewLogic.resolveActivityWave(
                isForegroundRunning: isForegroundRunning,
                subagents: subagents,
                backgroundTasks: insights?.backgroundTasks ?? [],
                armedTimers: armedTimers,
                activeGoal: activeGoal
            ) {
                OrbitMacStageOverviewActivityWaveView(model: wave) { section in
                    store.ui.openOverviewSectionRequest = section
                    store.toggleOverviewPanel(preferences: preferences, openOverride: true)
                }
            }
        }
    }
}

private struct OrbitMacStageTopPaginationOverlay: View {
    @Bindable var stageStore: OrbitStageStore
    @Bindable var controller: OrbitMacStageConversationController
    let isPaginatingJump: Bool
    let compactMode: Bool

    var body: some View {
        if stageStore.isLoadingOlderTurns || isPaginatingJump {
            let trailingReserve = compactMode ? 0.0 : controller.overviewReserveWidth
            let label = isPaginatingJump
                ? OrbitL10n.tr("Jumping to earlier turn…")
                : OrbitL10n.tr("Loading earlier turns…")
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .orbitLiquidGlassSurface(cornerRadius: 14)
            .padding(.top, 10)
            .padding(.trailing, trailingReserve)
            .allowsHitTesting(false)
        }
    }
}

/// 24pt non-hit-testing bottom scroll fade mask so scrolling turns soften cleanly behind the floating Composer.
private struct OrbitMacStageBottomFadeMaskOverlay: View {
    @Bindable var controller: OrbitMacStageConversationController
    let canvasColor: Color

    var body: some View {
        if !controller.isNearBottom {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(
                    colors: [
                        canvasColor.opacity(0),
                        canvasColor,
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 24)
                .padding(.bottom, max(64, controller.bottomDockInset - 20))
            }
            .allowsHitTesting(false)
        }
    }
}

/// Dedicated empty state when the user rewound a conversation all the way back to turn zero.
private struct OrbitMacStageRewoundEmptyOverlay: View {
    @Bindable var store: OrbitMacAppStore
    let scopeKey: String
    let cwd: String
    let gitBranch: String?
    let trailingReserve: CGFloat
    let palette: OrbitPalette

    var body: some View {
        if store.ui.rewoundToZeroScopes.contains(scopeKey) {
            let cleanBranch = gitBranch?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasBranch = (cleanBranch?.isEmpty == false)
            ZStack {
                palette.canvas
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(palette.fgFaint)
                    Text(OrbitL10n.tr("Conversation rewound to beginning — edit prompt below to continue"))
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                    if !cwd.isEmpty || hasBranch {
                        HStack(spacing: 6) {
                            if !cwd.isEmpty {
                                Text(OrbitPathLogic.shortPath(cwd))
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            if !cwd.isEmpty && hasBranch {
                                Text("·")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgFaint)
                            }
                            if let cleanBranch, !cleanBranch.isEmpty {
                                OrbitLucideIcon(.gitBranch, size: 11)
                                    .foregroundStyle(palette.fgMuted)
                                Text(cleanBranch)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3.5)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    }
                    HStack(spacing: 14) {
                        HStack(spacing: 5) {
                            OrbitMacKbdBadge("↵", compact: true)
                            Text(OrbitL10n.tr("Send"))
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgFaint)
                        }
                        HStack(spacing: 5) {
                            OrbitMacKbdBadge("⌘K", compact: true)
                            Text(OrbitL10n.tr("Commands"))
                                .font(.system(size: 11))
                                .foregroundStyle(palette.fgFaint)
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(24)
                .padding(.bottom, 64)
                .padding(.trailing, trailingReserve)
            }
            .environment(\.orbitPalette, palette)
            .allowsHitTesting(false)
        }
    }
}

/// 5-second slow-hydration retry banner when initial Stage load takes longer than expected.
private struct OrbitMacStageSlowHydrationOverlay: View {
    @Bindable var store: OrbitMacAppStore
    let stageStore: OrbitStageStore?
    let scopeKey: String
    let hasKnownHistory: Bool
    let hasTurns: Bool
    let trailingReserve: CGFloat

    @State private var showRetryBanner: Bool = false
    @State private var isRetrying: Bool = false

    private var isHydrating: Bool {
        !store.isDraftNewSession
            && (stageStore?.isHydrating == true || (hasKnownHistory && !hasTurns))
    }

    var body: some View {
        Group {
            if showRetryBanner && isHydrating {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                    Text(OrbitL10n.tr("Still loading conversation history…"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(nsColor: .labelColor))
                    Button {
                        retryHydration()
                    } label: {
                        if isRetrying {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Text(OrbitL10n.tr("Retry"))
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isRetrying)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .orbitLiquidGlassSurface(cornerRadius: 14)
                .padding(.top, 14)
                .padding(.trailing, trailingReserve)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .task(id: "\(scopeKey)::\(isHydrating)") {
            showRetryBanner = false
            guard isHydrating else { return }
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, isHydrating else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                showRetryBanner = true
            }
        }
    }

    private func retryHydration() {
        guard !isRetrying, let core = store.session?.core, let stageStore else { return }
        isRetrying = true
        Task { @MainActor in
            await stageStore.refreshDelta(core: core, forceFull: true)
            isRetrying = false
        }
    }
}

/// Crisp macOS 26 Liquid Glass stage-wide file drag-and-drop drop ring.
private struct OrbitMacStageFileDropOverlay: View {
    @Bindable var store: OrbitMacAppStore
    let trailingReserve: CGFloat

    var body: some View {
        if store.ui.isStageFileDropTargeted {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.accentColor.opacity(0.06))
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        Color.accentColor.opacity(0.65),
                        style: StrokeStyle(lineWidth: 2, dash: [7, 5])
                    )

                VStack(spacing: 8) {
                    Image(systemName: "paperclip.circle.fill")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                    Text(OrbitL10n.tr("Drop files to attach to prompt"))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .labelColor))
                    Text(OrbitL10n.tr("Files, images, PDFs & audio"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 16)
                .orbitLiquidGlassSurface(cornerRadius: 18)
            }
            .padding(.top, 16)
            .padding(.leading, 16)
            .padding(.trailing, 16 + trailingReserve)
            .padding(.bottom, 16)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}

/// Isolated Live Stall Detection Banner using deadline-based sleeping instead of a continuous
/// 1Hz `TimelineView` + 30Hz `turns.last` observation. Sleeps directly until the next stall
/// threshold (15s/30s/90s), ticks 1Hz ONLY while an active stall banner is on screen, and pauses
/// automatically whenever the app is hidden or occluded.
private struct OrbitMacStageLiveStallBanner: View {
    @Bindable var store: OrbitMacAppStore
    let stageStore: OrbitStageStore?
    let scope: OrbitSessionScopeKey

    @State private var activeStall: OrbitLiveStallState? = nil
    @State private var isInterrupting: Bool = false

    private var isForegroundRunning: Bool {
        stageStore?.agentCard?.isForegroundRunning ?? false
    }

    private static func phaseLabel(for phase: FfiForegroundTurnPhase?) -> String {
        switch phase {
        case .thinking: return "thinking"
        case .working: return "working"
        case .responding: return "responding"
        case .compacting: return "compacting"
        case nil: return "running"
        }
    }

    var body: some View {
        let running = isForegroundRunning
        let isVisible = OrbitMacAppVisibilityState.shared.isVisible
        let offline = store.ui.isNetworkOffline
        let queuedCount = stageStore?.agentCard?.queuedPrompts.count ?? 0

        Group {
            if running, let stall = activeStall {
                stallBannerView(stall: stall)
            }
        }
        .task(id: "\(scope.storageKey)::\(running)::\(isVisible)::\(offline)::\(queuedCount)") {
            guard running && isVisible else {
                if activeStall != nil { activeStall = nil }
                return
            }
            while !Task.isCancelled {
                let card = stageStore?.agentCard
                guard card?.isForegroundRunning == true else {
                    activeStall = nil
                    return
                }
                let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                let lastTurn = stageStore?.turns.last
                let startedAtMs = lastTurn?.startedAtMs ?? card?.foregroundStartedAtMs ?? nowMs
                let lastActivityMs = lastTurn?.latestActivityMs ?? card?.foregroundStartedAtMs
                let lastVisibleProgressMs = lastTurn?.latestVisibleProgressMs ?? lastTurn?.latestActivityMs
                let liveQueuedCount = card?.queuedPrompts.count ?? 0
                let stall = OrbitStageParityLogic.computeLiveStallState(
                    nowMs: nowMs,
                    startedAtMs: startedAtMs,
                    lastActivityMs: lastActivityMs,
                    lastVisibleProgressMs: lastVisibleProgressMs,
                    isNetworkOffline: store.ui.isNetworkOffline,
                    stallLabel: Self.phaseLabel(for: card?.foregroundPhase),
                    queuedNotificationCount: liveQueuedCount
                )

                let shouldShow = stall.isSilentStall || stall.isThinkingStall || stall.showInterruptContinue
                if shouldShow {
                    activeStall = stall
                    do {
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                    } catch {
                        return
                    }
                } else {
                    if activeStall != nil {
                        activeStall = nil
                    }
                    // Compute exact earliest deadline across silent/thinking/queued thresholds (capped to 10s).
                    let lastAct = lastActivityMs ?? startedAtMs
                    let lastVis = lastVisibleProgressMs ?? startedAtMs
                    let untilSilentMs = max(1_000, 30_000 - max(0, nowMs - lastAct))
                    let untilThinkingMs = max(1_000, 90_000 - max(0, nowMs - lastVis))
                    let untilQueuedMs: Int64 = liveQueuedCount > 0
                        ? max(1_000, 15_000 - max(0, nowMs - lastAct))
                        : Int64.max
                    let sleepMs = min(10_000, min(untilSilentMs, min(untilThinkingMs, untilQueuedMs)))
                    do {
                        try await Task.sleep(nanoseconds: UInt64(max(1_000, sleepMs)) * 1_000_000)
                    } catch {
                        return
                    }
                }
            }
        }
    }

    private func stallBannerView(stall: OrbitLiveStallState) -> some View {
        let headline: String = {
            if stall.isThinkingStall {
                return OrbitL10n.tr("Extended thinking — no visible output yet")
            }
            if stall.showInterruptContinue && !stall.isSilentStall {
                return OrbitL10n.tr("Queued message waiting for turn progress")
            }
            return OrbitL10n.tr("Response is taking longer than usual")
        }()
        let elapsedText = OrbitMacStageLogic.formatCompactDuration(ms: stall.elapsedMs)

        return HStack(spacing: 10) {
            Image(systemName: "hourglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(nsColor: .systemOrange))

            VStack(alignment: .leading, spacing: 1) {
                Text(headline)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)
                Text(OrbitL10n.fmt("Running for %@", elapsedText))
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }

            Spacer(minLength: 8)

            Button {
                triggerInterruptAndContinue()
            } label: {
                if isInterrupting {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Text(OrbitL10n.tr("Interrupt & Continue"))
                        .font(.system(size: 11.5, weight: .semibold))
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(nsColor: .systemOrange))
            .controlSize(.small)
            .disabled(isInterrupting)

            Button(OrbitL10n.tr("Stop")) {
                stopScopedAgent()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isInterrupting)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .orbitLiquidGlassSurface(cornerRadius: 14)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(nsColor: .systemOrange).opacity(0.45), lineWidth: 0.75)
        )
    }

    private func triggerInterruptAndContinue() {
        guard !isInterrupting else { return }
        isInterrupting = true
        Task { @MainActor in
            await store.interruptAgentAndContinue(
                hostId: scope.hostId,
                agentId: scope.agentId,
                followUpPrompt: nil
            )
            isInterrupting = false
        }
    }

    private func stopScopedAgent() {
        if store.activeScope == scope {
            store.stopActiveAgent()
            return
        }
        guard let core = store.session?.core else { return }
        let hostId = scope.hostId
        let agentId = scope.agentId
        Task { @MainActor in
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.interruptAgent(hostId: hostId, agentId: agentId)
            }
        }
    }
}

/// Main Stage bottom floating status overlay above the Composer dock (Live Stall Banner + Failover Dock
/// + optional standalone Pending Decisions Deck when not hosted by `OrbitStageContainerViewController`).
private struct OrbitMacStageFloatingDockOverlay: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var controller: OrbitMacStageConversationController
    let stageStore: OrbitStageStore?
    let scope: OrbitSessionScopeKey
    let maxColumnWidth: CGFloat
    let horizontalInset: CGFloat
    let trailingReserve: CGFloat
    let includePendingDecisions: Bool

    var body: some View {
        OrbitLiquidGlassGroup(spacing: 8) {
            VStack(spacing: 8) {
                OrbitMacStageLiveStallBanner(
                    store: store,
                    stageStore: stageStore,
                    scope: scope
                )

                OrbitMacStageFailoverDock(
                    store: store,
                    preferences: preferences,
                    hostId: scope.hostId,
                    agentId: scope.agentId
                )

                if includePendingDecisions, let stageStore {
                    OrbitMacStagePendingDecisionsDeck(
                        store: store,
                        preferences: preferences,
                        stageStore: stageStore,
                        hostId: scope.hostId,
                        agentId: scope.agentId
                    )
                }
            }
        }
        .frame(maxWidth: maxColumnWidth)
        .padding(.leading, horizontalInset)
        .padding(.trailing, horizontalInset + trailingReserve)
        .padding(.bottom, max(96, controller.bottomDockInset + 8))
    }
}

/// Subagent / Peer compact viewport footer mounting Live Stall + Failover + Pending Decisions (incl. Editable Plan Approval).
/// Each child collapses to `EmptyView` when inactive so the footer occupies 0pt whenever no card is active.
private struct OrbitMacStageCompactDecisionFooter: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let stageStore: OrbitStageStore?
    let scope: OrbitSessionScopeKey

    var body: some View {
        OrbitLiquidGlassGroup(spacing: 8) {
            VStack(spacing: 6) {
                OrbitMacStageLiveStallBanner(
                    store: store,
                    stageStore: stageStore,
                    scope: scope
                )

                OrbitMacStageFailoverDock(
                    store: store,
                    preferences: preferences,
                    hostId: scope.hostId,
                    agentId: scope.agentId
                )

                if let stageStore {
                    OrbitMacStagePendingDecisionsDeck(
                        store: store,
                        preferences: preferences,
                        stageStore: stageStore,
                        hostId: scope.hostId,
                        agentId: scope.agentId
                    )
                }
            }
        }
        .padding(.horizontal, 12)
    }
}

private struct OrbitStageCombinedFindMatch: Equatable, Identifiable {
    let id: String
    let turnKey: String?
    let seq: UInt64
    let occurrenceInTurn: Int
    let isLoaded: Bool
    let snippet: String
}

private struct OrbitMacStageFindOverlay: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var controller: OrbitMacStageConversationController
    let stageStore: OrbitStageStore?
    let scope: OrbitSessionScopeKey?

    @State private var loadedMatches: [OrbitStageCombinedFindMatch] = []
    @State private var unloadedMatches: [OrbitStageCombinedFindMatch] = []
    @State private var isSearchingRemote: Bool = false
    @State private var isPaginatingToMatch: Bool = false
    /// User-typed query debounce (`autoScroll: true`, 80ms) — never cancelled by streaming updates.
    @State private var queryDebounceTask: Task<Void, Never>? = nil
    /// Trailing throttle for 30Hz streaming updates (`autoScroll: false`, 250ms) — never starves!
    @State private var streamingRecomputeTask: Task<Void, Never>? = nil
    /// Debounced local + remote FTS5 history search task.
    @State private var remoteSearchTask: Task<Void, Never>? = nil
    /// Pagination jump task for stepping onto an unloaded earlier-history match.
    @State private var paginateJumpTask: Task<Void, Never>? = nil

    private var combinedMatches: [OrbitStageCombinedFindMatch] {
        loadedMatches + unloadedMatches
    }

    var body: some View {
        if controller.isFindOpen {
            HStack {
                Spacer()
                OrbitMacStageFindBar(
                    query: $controller.findQuery,
                    focusNonce: controller.findFocusNonce,
                    activeIndex: controller.activeFindMatchIndex,
                    totalMatches: combinedMatches.count,
                    unloadedCount: unloadedMatches.count,
                    isSearchingRemote: isSearchingRemote,
                    isPaginatingToMatch: isPaginatingToMatch,
                    onStep: { delta in
                        stepFindMatch(delta: delta)
                    },
                    onClose: {
                        cancelAllFindTasks()
                        loadedMatches = []
                        unloadedMatches = []
                        isSearchingRemote = false
                        isPaginatingToMatch = false
                        controller.closeFindBar()
                    }
                )
            }
            .padding(.top, 10)
            .padding(.trailing, 16 + controller.overviewReserveWidth)
            .onChange(of: controller.findQuery) { _, nextQuery in
                scheduleQueryDebounce(query: nextQuery, autoScroll: true, delayNs: 80_000_000)
            }
            .onChange(of: controller.findStepNonce) { _, _ in
                stepFindMatch(delta: controller.findStepDelta)
            }
            .onChange(of: stageStore?.scope) { _, _ in
                cancelAllFindTasks()
                loadedMatches = []
                unloadedMatches = []
                isSearchingRemote = false
                isPaginatingToMatch = false
                controller.activeFindMatchIndex = 0
                if !controller.findQuery.isEmpty {
                    scheduleQueryDebounce(query: controller.findQuery, autoScroll: false, delayNs: 60_000_000)
                }
            }
            .onChange(of: stageStore?.turns.count ?? 0) { _, _ in
                if !controller.findQuery.isEmpty && !isPaginatingToMatch {
                    scheduleStreamingRecompute(delayNs: 120_000_000)
                }
            }
            .onChange(of: stageStore?.revision ?? 0) { _, _ in
                if !controller.findQuery.isEmpty && !isPaginatingToMatch {
                    scheduleStreamingRecompute(delayNs: 250_000_000)
                }
            }
            .onDisappear {
                cancelAllFindTasks()
            }
        }
    }

    private func cancelAllFindTasks() {
        queryDebounceTask?.cancel()
        queryDebounceTask = nil
        streamingRecomputeTask?.cancel()
        streamingRecomputeTask = nil
        remoteSearchTask?.cancel()
        remoteSearchTask = nil
        paginateJumpTask?.cancel()
        paginateJumpTask = nil
    }

    private func applyMatchesSynchronously(query: String, autoScroll: Bool, triggerRemote: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            remoteSearchTask?.cancel()
            remoteSearchTask = nil
            loadedMatches = []
            unloadedMatches = []
            isSearchingRemote = false
            controller.effectiveHighlightQuery = ""
            if !controller.matchingFindTurnKeys.isEmpty {
                controller.matchingFindTurnKeys = []
            }
            controller.activeFindMatchIndex = 0
            controller.highlightedTurnKey = nil
            return
        }

        let currentCombined = combinedMatches
        let previousMatchId: String? = currentCombined.indices.contains(controller.activeFindMatchIndex)
            ? currentCombined[controller.activeFindMatchIndex].id
            : nil
        let previousTurnKey: String? = currentCombined.indices.contains(controller.activeFindMatchIndex)
            ? currentCombined[controller.activeFindMatchIndex].turnKey
            : nil

        let turns = stageStore?.turns ?? []
        let built = Self.buildLoadedOccurrenceMatches(
            query: trimmed,
            in: turns,
            stageStore: stageStore
        )
        loadedMatches = built.matches
        if controller.matchingFindTurnKeys != built.matchingTurnKeys {
            controller.matchingFindTurnKeys = built.matchingTurnKeys
        }
        // Prune any previously fetched remote hits that are now loaded in `turns`.
        if !unloadedMatches.isEmpty {
            let oldestSeq = stageStore?.oldestLoadedSeq ?? 0
            let hasOlder = stageStore?.effectiveHasOlderHistory ?? false
            unloadedMatches = hasOlder
                ? unloadedMatches.filter { hit in
                    (oldestSeq == 0 || hit.seq < oldestSeq)
                        && OrbitMacStageConversationView.resolveExactTurnKey(forSeq: hit.seq, in: turns) == nil
                }
                : []
        }

        controller.effectiveHighlightQuery = query
        let nextCombined = loadedMatches + unloadedMatches

        if autoScroll {
            controller.activeFindMatchIndex = 0
            if let first = nextCombined.first, let turnKey = first.turnKey {
                controller.requestScrollToTurn(turnKey, highlight: true)
            } else {
                controller.highlightedTurnKey = nil
            }
        } else {
            if let previousMatchId,
               let preservedIdx = nextCombined.firstIndex(where: { $0.id == previousMatchId }) {
                controller.activeFindMatchIndex = preservedIdx
            } else if let previousTurnKey,
                      let preservedIdx = nextCombined.firstIndex(where: { $0.turnKey == previousTurnKey }) {
                controller.activeFindMatchIndex = preservedIdx
            } else if !nextCombined.isEmpty {
                controller.activeFindMatchIndex = min(controller.activeFindMatchIndex, nextCombined.count - 1)
            } else {
                controller.activeFindMatchIndex = 0
                controller.highlightedTurnKey = nil
            }
        }

        if triggerRemote {
            scheduleRemoteHistorySearch(query: trimmed)
        }
    }

    private func scheduleRemoteHistorySearch(query: String) {
        remoteSearchTask?.cancel()
        remoteSearchTask = nil
        guard let scope,
              let stageStore,
              stageStore.effectiveHasOlderHistory else {
            unloadedMatches = []
            isSearchingRemote = false
            return
        }

        isSearchingRemote = true
        let expectedScope = scope
        remoteSearchTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 140_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, controller.isFindOpen else {
                isSearchingRemote = false
                return
            }

            let hits = await store.searchMessagesCombined(
                query: query,
                hostId: expectedScope.hostId,
                agentId: expectedScope.agentId,
                limit: 60
            )
            guard !Task.isCancelled,
                  controller.isFindOpen,
                  controller.findQuery.trimmingCharacters(in: .whitespacesAndNewlines) == query else {
                isSearchingRemote = false
                return
            }

            let turns = self.stageStore?.turns ?? []
            let oldestSeq = self.stageStore?.oldestLoadedSeq ?? 0
            let hasOlder = self.stageStore?.effectiveHasOlderHistory ?? false

            var seenSeqs = Set<UInt64>()
            var earlier: [OrbitStageCombinedFindMatch] = []
            if hasOlder {
                for hit in hits where hit.hostId == expectedScope.hostId && hit.agentId == expectedScope.agentId {
                    guard hit.seq > 0 else { continue }
                    guard oldestSeq == 0 || hit.seq < oldestSeq else { continue }
                    guard OrbitMacStageConversationView.resolveExactTurnKey(forSeq: hit.seq, in: turns) == nil else {
                        continue
                    }
                    guard seenSeqs.insert(hit.seq).inserted else { continue }
                    earlier.append(
                        OrbitStageCombinedFindMatch(
                            id: "remote:\(hit.seq)",
                            turnKey: nil,
                            seq: hit.seq,
                            occurrenceInTurn: 0,
                            isLoaded: false,
                            snippet: hit.snippet
                        )
                    )
                }
            }
            // Order unloaded hits newest-first so stepping past loaded matches walks smoothly backward.
            earlier.sort { $0.seq > $1.seq }
            unloadedMatches = earlier
            isSearchingRemote = false

            let total = loadedMatches.count + unloadedMatches.count
            if total == 0 {
                controller.activeFindMatchIndex = 0
            } else if controller.activeFindMatchIndex >= total {
                controller.activeFindMatchIndex = total - 1
            }
        }
    }

    private func scheduleQueryDebounce(query: String, autoScroll: Bool, delayNs: UInt64) {
        queryDebounceTask?.cancel()
        queryDebounceTask = nil
        streamingRecomputeTask?.cancel()
        streamingRecomputeTask = nil
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            applyMatchesSynchronously(query: query, autoScroll: autoScroll, triggerRemote: false)
            return
        }
        queryDebounceTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            guard !Task.isCancelled, controller.isFindOpen else { return }
            queryDebounceTask = nil
            applyMatchesSynchronously(query: query, autoScroll: autoScroll, triggerRemote: true)
        }
    }

    /// Trailing throttle for streaming updates: never cancels an in-flight `queryDebounceTask`
    /// (`autoScroll: true`) and never resets its own timer when tokens stream at 30Hz.
    private func scheduleStreamingRecompute(delayNs: UInt64) {
        guard queryDebounceTask == nil, streamingRecomputeTask == nil else { return }
        streamingRecomputeTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            streamingRecomputeTask = nil
            guard !Task.isCancelled, controller.isFindOpen, queryDebounceTask == nil else { return }
            applyMatchesSynchronously(query: controller.findQuery, autoScroll: false, triggerRemote: false)
        }
    }

    private func stepFindMatch(delta: Int) {
        let isFreshQuery = controller.effectiveHighlightQuery != controller.findQuery
        if isFreshQuery {
            queryDebounceTask?.cancel()
            queryDebounceTask = nil
            streamingRecomputeTask?.cancel()
            streamingRecomputeTask = nil
            applyMatchesSynchronously(query: controller.findQuery, autoScroll: false, triggerRemote: true)
        }
        let matches = combinedMatches
        guard !matches.isEmpty else { return }
        let count = matches.count
        let next = isFreshQuery
            ? (delta >= 0 ? 0 : count - 1)
            : (controller.activeFindMatchIndex + delta + count) % count
        controller.activeFindMatchIndex = next
        let chosen = matches[next]

        if let turnKey = chosen.turnKey, chosen.isLoaded {
            controller.requestScrollToTurn(turnKey, highlight: true)
            return
        }

        // Unloaded earlier-history hit: auto-paginate seamlessly to its sequence and focus it!
        paginateToUnloadedMatch(chosen)
    }

    private func paginateToUnloadedMatch(_ match: OrbitStageCombinedFindMatch) {
        paginateJumpTask?.cancel()
        guard let stageStore, let core = store.session?.core else { return }
        let targetSeq = match.seq
        let activeQuery = controller.findQuery

        isPaginatingToMatch = true
        paginateJumpTask = Task { @MainActor in
            defer {
                isPaginatingToMatch = false
            }
            _ = await stageStore.paginateUntilSeqLoaded(
                targetSeq: targetSeq,
                maxPages: 30,
                core: core
            )
            guard !Task.isCancelled, controller.isFindOpen else { return }

            // Recompute loaded + unloaded sets now that earlier turns are hydrated.
            applyMatchesSynchronously(query: activeQuery, autoScroll: false, triggerRemote: false)
            if let resolvedKey = OrbitMacStageConversationView.resolveTurnKey(
                forSeq: targetSeq,
                in: stageStore.turns
            ) {
                if let loadedIdx = loadedMatches.firstIndex(where: { $0.turnKey == resolvedKey }) {
                    controller.activeFindMatchIndex = loadedIdx
                }
                await OrbitMacStageConversationView.yieldForNextLayoutPass()
                guard !Task.isCancelled else { return }
                controller.requestScrollToTurn(resolvedKey, highlight: true)
            }
        }
    }

    /// Single-pass per-occurrence match scan (capped at 25 per turn for 120Hz responsiveness)
    /// backed by lazy per-turn `stageStore.turnSearchText(for: turn)` memoization.
    private static func buildLoadedOccurrenceMatches(
        query: String,
        in turns: [FfiStageTurn],
        stageStore: OrbitStageStore?
    ) -> (matches: [OrbitStageCombinedFindMatch], matchingTurnKeys: Set<String>) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !turns.isEmpty else { return ([], []) }

        if let stageStore {
            let cap = 25
            let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            var out: [OrbitStageCombinedFindMatch] = []
            var keys = Set<String>()

            for turn in turns {
                let haystack = stageStore.turnSearchText(for: turn)
                guard !haystack.isEmpty else { continue }
                var count = 0
                var firstSnippet: String = ""
                var searchStart = haystack.startIndex
                while count < cap,
                      let range = haystack.range(of: trimmed, options: options, range: searchStart..<haystack.endIndex) {
                    if count == 0 {
                        let snippetLower = haystack.index(range.lowerBound, offsetBy: -24, limitedBy: haystack.startIndex) ?? haystack.startIndex
                        let snippetUpper = haystack.index(range.upperBound, offsetBy: 56, limitedBy: haystack.endIndex) ?? haystack.endIndex
                        let rawSlice = String(haystack[snippetLower..<snippetUpper])
                            .replacingOccurrences(of: "\n", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        firstSnippet = rawSlice.count > 80 ? String(rawSlice.prefix(79)) + "…" : rawSlice
                    }
                    count += 1
                    searchStart = range.upperBound
                }
                if count > 0 {
                    keys.insert(turn.key)
                    for occ in 0..<count {
                        out.append(
                            OrbitStageCombinedFindMatch(
                                id: "loaded:\(turn.key):\(occ)",
                                turnKey: turn.key,
                                seq: turn.anchorSeq,
                                occurrenceInTurn: occ,
                                isLoaded: true,
                                snippet: firstSnippet
                            )
                        )
                    }
                }
            }
            return (out, keys)
        }

        let summaries = OrbitMacStageLogic.findMatchesWithOccurrences(
            query: trimmed,
            in: turns,
            maxOccurrencesPerTurn: 25
        )
        guard !summaries.isEmpty else { return ([], []) }
        var out: [OrbitStageCombinedFindMatch] = []
        out.reserveCapacity(summaries.count * 2)
        var keys = Set<String>()
        keys.reserveCapacity(summaries.count)

        for summary in summaries {
            keys.insert(summary.turnKey)
            for occ in 0..<max(1, summary.occurrenceCount) {
                out.append(
                    OrbitStageCombinedFindMatch(
                        id: "loaded:\(summary.turnKey):\(occ)",
                        turnKey: summary.turnKey,
                        seq: summary.anchorSeq,
                        occurrenceInTurn: occ,
                        isLoaded: true,
                        snippet: summary.preview
                    )
                )
            }
        }
        return (out, keys)
    }
}

private struct OrbitMacStageJumpToLatestOverlay: View {
    @Bindable var controller: OrbitMacStageConversationController
    let stageStore: OrbitStageStore?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Short-circuit BEFORE reading `agentCard` while pinned at bottom (95%+ of the time).
        let showButton = !controller.isNearBottom && (stageStore?.hasTurns == true)
        let isRunning = showButton && (stageStore?.agentCard?.isForegroundRunning ?? false)
        let shouldPulse = isRunning && !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible

        VStack {
            Spacer()
            if showButton {
                Button {
                    controller.requestScrollToBottom()
                } label: {
                    jumpToLatestCircleSurface {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .symbolEffect(
                                .pulse.byLayer,
                                options: .repeating.speed(0.75),
                                isActive: shouldPulse
                            )
                    }
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(isRunning ? OrbitL10n.tr("Running") : "")
                .help(OrbitL10n.tr("Jump to latest"))
                .padding(.bottom, max(96, controller.bottomDockInset - 2))
                .padding(.trailing, controller.overviewReserveWidth)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(.easeOut(duration: 0.16), value: showButton)
    }

    @ViewBuilder
    private func jumpToLatestCircleSurface<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(macOS 26.0, *) {
            content()
                .frame(width: 30, height: 30)
                .glassEffect(.regular.interactive(), in: Circle())
        } else {
            content()
                .frame(width: 30, height: 30)
                .background(
                    Circle()
                        .fill(.regularMaterial)
                        .shadow(color: Color.black.opacity(0.14), radius: 6, y: 2)
                )
                .overlay(Circle().strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5))
        }
    }
}

private struct OrbitMacRewindSheetPresenter: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var rewindState: OrbitStageRewindSheetState

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .sheet(isPresented: Binding(
                get: { rewindState.request != nil },
                set: {
                    if !$0 {
                        rewindState.request = nil
                    }
                }
            )) {
                if let req = rewindState.request {
                    OrbitMacStageRewindSheet(
                        store: store,
                        hostId: req.hostId,
                        agentId: req.agentId,
                        toBeforeSeq: req.seq,
                        promptText: req.promptText,
                        onDismiss: {
                            rewindState.request = nil
                        }
                    )
                }
            }
    }
}

// MARK: - Zero-Render Turn Frame Registry (Outline Jump Rail & Exact Turn Scrolling)

@MainActor
private final class OrbitMacStageTurnAnchorRegistry {
    private(set) var framesByKey: [String: CGRect] = [:]

    func update(turnKey: String, frame: CGRect) {
        guard frame.height > 0 else { return }
        framesByKey[turnKey] = frame
    }

    func frame(for turnKey: String) -> CGRect? {
        framesByKey[turnKey]
    }

    func removeAll() {
        framesByKey.removeAll(keepingCapacity: true)
    }

    func prune(keeping validKeys: Set<String>) {
        guard framesByKey.count > validKeys.count + 8 else { return }
        framesByKey = framesByKey.filter { validKeys.contains($0.key) }
    }
}

private struct OrbitMacTurnFrameReporter: View {
    static let coordinateSpaceName = "orbitStageScrollContent"
    let turnKey: String
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry

    var body: some View {
        GeometryReader { proxy in
            let rect = proxy.frame(in: .named(Self.coordinateSpaceName))
            Color.clear
                .onAppear {
                    anchorRegistry.update(turnKey: turnKey, frame: rect)
                }
                .onChange(of: rect) { _, nextRect in
                    anchorRegistry.update(turnKey: turnKey, frame: nextRect)
                }
        }
    }
}

// MARK: - AppKit NSScrollView Observer Probe (Exact Bottom Pinning, Zero-Drift Prepend & Top Pagination)

@MainActor
private final class OrbitMacScrollProbeView: NSView {
    var onHierarchyChanged: ((NSView) -> Void)?

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        onHierarchyChanged?(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onHierarchyChanged?(self)
    }
}

private struct OrbitMacScrollViewObserver: NSViewRepresentable {
    let scopeKey: String
    let turnsCount: Int
    let contentRevision: UInt64
    let latestSeq: UInt64
    let oldestLoadedSeq: UInt64
    let prependCommitVersion: UInt64
    let canPaginateTop: Bool
    let isLoadingOlderTurns: Bool
    let scrollToBottomNonce: Int
    let scrollToTurnKey: String?
    let scrollToTurnNonce: Int
    let orderedTurnKeys: [String]
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry
    let onNearBottomChanged: (Bool) -> Void
    let onActiveTurnChanged: (String?) -> Void
    let onVisibleTurnRangeChanged: (ClosedRange<Int>?) -> Void
    let onFallbackScrollToTurn: (String) -> Void
    let onReachedTop: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let probe = OrbitMacScrollProbeView(frame: .zero)
        probe.isHidden = true
        let coordinator = context.coordinator
        probe.onHierarchyChanged = { [weak coordinator] view in
            coordinator?.handleProbeHierarchyChanged(view)
        }
        coordinator.syncFromSwiftUI(self, probeView: probe)
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.syncFromSwiftUI(self, probeView: nsView)
    }

    @MainActor
    final class Coordinator {
        weak var observedScrollView: NSScrollView?
        private weak var observedDocumentView: NSView?
        private var boundsObserver: NSObjectProtocol?
        private var docFrameObserver: NSObjectProtocol?
        private var willLiveScrollObserver: NSObjectProtocol?
        private var didLiveScrollObserver: NSObjectProtocol?

        private var onNearBottom: ((Bool) -> Void)?
        private var onActiveTurnChanged: ((String?) -> Void)?
        private var onVisibleTurnRangeChanged: ((ClosedRange<Int>?) -> Void)?
        private var onFallbackScrollToTurn: ((String) -> Void)?
        private var onTop: (() -> Void)?
        private var orderedTurnKeys: [String] = []
        private var anchorRegistry: OrbitMacStageTurnAnchorRegistry?

        private var lastScopeKey: String = ""
        private var lastTurnsCount: Int = 0
        private var lastContentRevision: UInt64 = 0
        private var lastLatestSeq: UInt64 = 0
        private var lastOldestLoadedSeq: UInt64 = 0
        private var lastPrependVersion: UInt64 = 0
        private var lastScrollToBottomNonce: Int = 0
        private var lastScrollToTurnNonce: Int = 0

        private var lastKnownContentHeight: CGFloat = 0
        private var lastKnownOriginY: CGFloat = 0
        private var lastReportedNearBottom: Bool = true
        private var lastReportedActiveTurnKey: String? = nil
        private var lastReportedVisibleRange: ClosedRange<Int>? = nil

        private var isPinnedToBottom: Bool = true
        private var isLiveScrolling: Bool = false
        private var programmaticScrollDepth: Int = 0
        private var isProgrammaticScroll: Bool { programmaticScrollDepth > 0 }
        private var isRestoringPrepend: Bool = false
        private var initialScrollSettled: Bool = false
        private var canPaginateTop: Bool = false
        private var lastIsLoadingOlderTurns: Bool = false
        private var topPaginationLatched: Bool = false
        private var initialScrollToken: UInt64 = 0
        private struct PrependSnapshot {
            let anchorTurnKey: String?
            let anchorPrevMinY: CGFloat
            let anchorIntraOffsetY: CGFloat
            let prevHeight: CGFloat
            let prevOriginY: CGFloat
            let token: UInt64
        }
        private var prePrependSnapshot: PrependSnapshot? = nil
        private var pendingPrepend: PrependSnapshot? = nil
        private var prependToken: UInt64 = 0

        deinit {
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            if let docFrameObserver { NotificationCenter.default.removeObserver(docFrameObserver) }
            if let willLiveScrollObserver { NotificationCenter.default.removeObserver(willLiveScrollObserver) }
            if let didLiveScrollObserver { NotificationCenter.default.removeObserver(didLiveScrollObserver) }
        }

        func syncFromSwiftUI(_ rep: OrbitMacScrollViewObserver, probeView: NSView) {
            onNearBottom = rep.onNearBottomChanged
            onActiveTurnChanged = rep.onActiveTurnChanged
            onVisibleTurnRangeChanged = rep.onVisibleTurnRangeChanged
            onFallbackScrollToTurn = rep.onFallbackScrollToTurn
            onTop = rep.onReachedTop
            anchorRegistry = rep.anchorRegistry

            attachIfNeeded(to: probeView)
            reattachDocumentObserverIfNeeded()

            let scopeChanged = rep.scopeKey != lastScopeKey
            let prependChanged = !scopeChanged && rep.prependCommitVersion != lastPrependVersion
            let oldestChanged = !scopeChanged && rep.oldestLoadedSeq != lastOldestLoadedSeq
            let prevTurnsCount = lastTurnsCount
            let turnsCountChanged = rep.turnsCount != lastTurnsCount
            let contentChanged = !scopeChanged && !prependChanged && (
                turnsCountChanged
                    || rep.contentRevision != lastContentRevision
                    || rep.latestSeq != lastLatestSeq
            )
            let explicitScrollBottom = rep.scrollToBottomNonce != lastScrollToBottomNonce
            let explicitScrollTurn = rep.scrollToTurnNonce != lastScrollToTurnNonce
            let loadingFinished = lastIsLoadingOlderTurns && !rep.isLoadingOlderTurns
            canPaginateTop = rep.canPaginateTop
            lastIsLoadingOlderTurns = rep.isLoadingOlderTurns

            let keysChanged = scopeChanged
                || turnsCountChanged
                || prependChanged
                || oldestChanged
                || orderedTurnKeys.first != rep.orderedTurnKeys.first
                || orderedTurnKeys.last != rep.orderedTurnKeys.last
                || (contentChanged && orderedTurnKeys != rep.orderedTurnKeys)
            if keysChanged {
                orderedTurnKeys = rep.orderedTurnKeys
                rep.anchorRegistry.prune(keeping: Set(rep.orderedTurnKeys))
            }

            lastScopeKey = rep.scopeKey
            lastTurnsCount = rep.turnsCount
            lastContentRevision = rep.contentRevision
            lastLatestSeq = rep.latestSeq
            lastOldestLoadedSeq = rep.oldestLoadedSeq
            lastPrependVersion = rep.prependCommitVersion
            lastScrollToBottomNonce = rep.scrollToBottomNonce
            lastScrollToTurnNonce = rep.scrollToTurnNonce

            if prependChanged || oldestChanged || loadingFinished {
                topPaginationLatched = false
            }

            if scopeChanged {
                initialScrollSettled = false
                topPaginationLatched = false
                isPinnedToBottom = true
                isRestoringPrepend = false
                prePrependSnapshot = nil
                pendingPrepend = nil
                lastReportedNearBottom = true
                lastReportedActiveTurnKey = nil
                lastReportedVisibleRange = nil
                DispatchQueue.main.async { [weak self] in
                    self?.onNearBottom?(true)
                    self?.onVisibleTurnRangeChanged?(nil)
                }
                if rep.turnsCount > 0 {
                    scheduleInitialBottomSettle(for: rep.scopeKey)
                }
                return
            }

            // Always honor explicit user/deep-link scroll requests BEFORE prepend compensation
            // so pagination-followed-by-jump (deep link / Find match) is never dropped.
            if explicitScrollBottom {
                cancelPendingPrepend()
                isPinnedToBottom = true
                publishNearBottom(true)
                scheduleScrollToBottom(animated: true)
                return
            }

            if explicitScrollTurn, let targetKey = rep.scrollToTurnKey {
                cancelPendingPrepend()
                scrollToTurn(key: targetKey)
                return
            }

            if prependChanged {
                beginPrependCompensation()
                return
            }

            if !initialScrollSettled && prevTurnsCount == 0 && rep.turnsCount > 0 {
                isPinnedToBottom = true
                scheduleInitialBottomSettle(for: rep.scopeKey)
                return
            }

            // Streaming growth is handled synchronously by `handleDocumentFrameDidChange`; only
            // fall back here if height hasn't yet notified so we avoid double scroll passes per tick.
            if contentChanged && isPinnedToBottom && !isLiveScrolling && !isRestoringPrepend {
                if let docHeight = observedScrollView?.documentView?.frame.height,
                   abs(docHeight - lastKnownContentHeight) > 0.5 {
                    followBottomForwardIfPinned()
                }
            }
        }

        func handleProbeHierarchyChanged(_ view: NSView) {
            if let scrollView = view.enclosingScrollView {
                let wasAttached = observedScrollView === scrollView
                installObservers(on: scrollView)
                if !wasAttached && !initialScrollSettled && lastTurnsCount > 0 {
                    scheduleInitialBottomSettle(for: lastScopeKey)
                }
            }
        }

        private func attachIfNeeded(to view: NSView) {
            if observedScrollView != nil { return }
            if let immediateScrollView = view.enclosingScrollView {
                installObservers(on: immediateScrollView)
                return
            }
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, let scrollView = view.enclosingScrollView else { return }
                let wasAttached = self.observedScrollView === scrollView
                self.installObservers(on: scrollView)
                if !wasAttached && !self.initialScrollSettled && self.lastTurnsCount > 0 {
                    self.scheduleInitialBottomSettle(for: self.lastScopeKey)
                }
            }
        }

        private func installObservers(on scrollView: NSScrollView) {
            guard observedScrollView !== scrollView else { return }
            if let old = boundsObserver { NotificationCenter.default.removeObserver(old) }
            if let old = willLiveScrollObserver { NotificationCenter.default.removeObserver(old) }
            if let old = didLiveScrollObserver { NotificationCenter.default.removeObserver(old) }

            observedScrollView = scrollView
            scrollView.contentView.postsBoundsChangedNotifications = true

            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleBoundsDidChange()
                }
            }

            willLiveScrollObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isLiveScrolling = true
                    self.cancelPendingPrepend()
                }
            }

            didLiveScrollObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isLiveScrolling = false
                    self.handleBoundsDidChange()
                }
            }

            reattachDocumentObserverIfNeeded()
        }

        private func reattachDocumentObserverIfNeeded() {
            guard let docView = observedScrollView?.documentView else { return }
            guard observedDocumentView !== docView else { return }
            if let old = docFrameObserver {
                NotificationCenter.default.removeObserver(old)
            }
            observedDocumentView = docView
            docView.postsFrameChangedNotifications = true
            docFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: docView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDocumentFrameDidChange()
                }
            }
            lastKnownContentHeight = docView.frame.height
            lastKnownOriginY = observedScrollView?.contentView.bounds.origin.y ?? 0
        }

        private func publishNearBottom(_ nearBottom: Bool) {
            guard nearBottom != lastReportedNearBottom else { return }
            lastReportedNearBottom = nearBottom
            DispatchQueue.main.async { [weak self] in
                self?.onNearBottom?(nearBottom)
            }
        }

        private func publishActiveTurn(_ turnKey: String?) {
            guard turnKey != lastReportedActiveTurnKey else { return }
            lastReportedActiveTurnKey = turnKey
            DispatchQueue.main.async { [weak self] in
                self?.onActiveTurnChanged?(turnKey)
            }
        }

        private func publishVisibleTurnRange(_ range: ClosedRange<Int>?) {
            if let prev = lastReportedVisibleRange, let next = range {
                if abs(prev.lowerBound - next.lowerBound) < 2 && abs(prev.upperBound - next.upperBound) < 2 {
                    return
                }
            } else if lastReportedVisibleRange == nil && range == nil {
                return
            }
            lastReportedVisibleRange = range
            DispatchQueue.main.async { [weak self] in
                self?.onVisibleTurnRangeChanged?(range)
            }
        }

        private func publishReachedTop() {
            DispatchQueue.main.async { [weak self] in
                self?.onTop?()
            }
        }

        private func cancelPendingPrepend() {
            prePrependSnapshot = nil
            pendingPrepend = nil
            isRestoringPrepend = false
        }

        private func makeGeometry(scrollView: NSScrollView, docView: NSView) -> OrbitMacStageScrollGeometry {
            let clipView = scrollView.contentView
            let insets = clipView.contentInsets
            return OrbitMacStageScrollGeometry(
                documentHeight: docView.frame.height,
                visibleHeight: clipView.bounds.height,
                contentOriginY: clipView.bounds.origin.y,
                topInset: insets.top,
                bottomInset: insets.bottom,
                isFlipped: docView.isFlipped
            )
        }

        private func scheduleInitialBottomSettle(for expectedScope: String) {
            initialScrollToken &+= 1
            let token = initialScrollToken
            DispatchQueue.main.async { [weak self] in
                guard let self, self.initialScrollToken == token, self.lastScopeKey == expectedScope else { return }
                let firstPassOk = self.performScrollToBottom(animated: false, allowLayoutPass: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                    guard let self, self.initialScrollToken == token, self.lastScopeKey == expectedScope else { return }
                    var settled = firstPassOk
                    if self.isPinnedToBottom && !self.isLiveScrolling {
                        if self.performScrollToBottom(animated: false, allowLayoutPass: true) {
                            settled = true
                        }
                    } else if (self.observedScrollView?.documentView?.frame.height ?? 0) > 0 {
                        // User intentionally scrolled up during initial settle: mark settled anyway
                        // so top-pagination is NEVER permanently locked out.
                        settled = true
                    }
                    if settled {
                        self.initialScrollSettled = true
                        self.updateActiveTurnFromCurrentBounds()
                    }
                }
            }
        }

        private func scheduleScrollToBottom(animated: Bool) {
            DispatchQueue.main.async { [weak self] in
                self?.performScrollToBottom(animated: animated, allowLayoutPass: true)
            }
        }

        @discardableResult
        private func performScrollToBottom(animated: Bool, allowLayoutPass: Bool = true) -> Bool {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return false }
            if allowLayoutPass {
                scrollView.layoutSubtreeIfNeeded()
            }
            guard docView.frame.height > 0 else { return false }
            let clipView = scrollView.contentView
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            let targetY = geometry.bottomOriginY

            isPinnedToBottom = true
            programmaticScrollDepth += 1
            if animated {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    clipView.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
                }, completionHandler: { [weak self, weak scrollView] in
                    Task { @MainActor [weak self, weak scrollView] in
                        guard let self else { return }
                        self.programmaticScrollDepth = max(0, self.programmaticScrollDepth - 1)
                        guard let scrollView else { return }
                        scrollView.reflectScrolledClipView(scrollView.contentView)
                        self.lastKnownContentHeight = scrollView.documentView?.frame.height ?? self.lastKnownContentHeight
                        self.lastKnownOriginY = scrollView.contentView.bounds.origin.y
                        self.publishNearBottom(true)
                        self.updateActiveTurnFromCurrentBounds()
                    }
                })
            } else {
                clipView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(clipView)
                lastKnownContentHeight = docView.frame.height
                lastKnownOriginY = clipView.bounds.origin.y
                programmaticScrollDepth = max(0, programmaticScrollDepth - 1)
                publishNearBottom(true)
                updateActiveTurnFromCurrentBounds()
            }
            return true
        }

        private func followBottomForwardIfPinned() {
            guard isPinnedToBottom,
                  !isLiveScrolling,
                  !isRestoringPrepend,
                  !isProgrammaticScroll,
                  let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }
            let clipView = scrollView.contentView
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            guard let forwardY = geometry.forwardAutoFollowOriginY else {
                lastKnownContentHeight = docView.frame.height
                lastKnownOriginY = clipView.bounds.origin.y
                updateActiveTurn(using: geometry)
                return
            }
            programmaticScrollDepth += 1
            clipView.setBoundsOrigin(NSPoint(x: 0, y: forwardY))
            scrollView.reflectScrolledClipView(clipView)
            lastKnownContentHeight = docView.frame.height
            lastKnownOriginY = clipView.bounds.origin.y
            programmaticScrollDepth = max(0, programmaticScrollDepth - 1)
            publishNearBottom(true)
            let updatedGeometry = makeGeometry(scrollView: scrollView, docView: docView)
            updateActiveTurn(using: updatedGeometry)
        }

        private func scrollToTurn(key: String) {
            isPinnedToBottom = false
            if anchorRegistry?.frame(for: key) == nil {
                observedScrollView?.layoutSubtreeIfNeeded()
            }
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView,
                  let frame = anchorRegistry?.frame(for: key) else {
                programmaticScrollDepth += 1
                onFallbackScrollToTurn?(key)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.observedScrollView?.layoutSubtreeIfNeeded()
                    self.programmaticScrollDepth = max(0, self.programmaticScrollDepth - 1)
                    self.handleBoundsDidChange()
                }
                return
            }
            let clipView = scrollView.contentView
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            let targetY = geometry.originYForTurn(frameMinY: frame.minY, topPadding: 16)
            programmaticScrollDepth += 1
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clipView.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
            }, completionHandler: { [weak self, weak scrollView] in
                Task { @MainActor [weak self, weak scrollView] in
                    guard let self else { return }
                    self.programmaticScrollDepth = max(0, self.programmaticScrollDepth - 1)
                    guard let scrollView else { return }
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    self.handleBoundsDidChange()
                }
            })
        }

        private func capturePrePrependSnapshot(scrollView: NSScrollView, docView: NSView, token: UInt64) -> PrependSnapshot {
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            let topY = geometry.distanceFromTop
            var anchorKey: String? = nil
            var anchorPrevMinY: CGFloat = 0
            var intraOffset: CGFloat = 0
            if let anchorRegistry {
                if let resolved = OrbitMacStageLogic.resolveActiveVisibleTurnKey(
                    framesByKey: anchorRegistry.framesByKey,
                    orderedTurnKeys: orderedTurnKeys,
                    viewportAnchorY: topY + 24
                ), let rect = anchorRegistry.frame(for: resolved) {
                    anchorKey = resolved
                    anchorPrevMinY = rect.minY
                    intraOffset = topY - rect.minY
                }
            }
            return PrependSnapshot(
                anchorTurnKey: anchorKey,
                anchorPrevMinY: anchorPrevMinY,
                anchorIntraOffsetY: intraOffset,
                prevHeight: docView.frame.height,
                prevOriginY: geometry.contentOriginY,
                token: token
            )
        }

        private func beginPrependCompensation() {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView,
                  lastKnownContentHeight > 0 else { return }
            prependToken &+= 1
            let token = prependToken
            let snapshot: PrependSnapshot
            if let captured = prePrependSnapshot {
                snapshot = PrependSnapshot(
                    anchorTurnKey: captured.anchorTurnKey,
                    anchorPrevMinY: captured.anchorPrevMinY,
                    anchorIntraOffsetY: captured.anchorIntraOffsetY,
                    prevHeight: captured.prevHeight,
                    prevOriginY: captured.prevOriginY,
                    token: token
                )
                prePrependSnapshot = nil
            } else {
                snapshot = capturePrePrependSnapshot(scrollView: scrollView, docView: docView, token: token)
            }
            isPinnedToBottom = false
            isRestoringPrepend = true
            pendingPrepend = snapshot

            _ = tryApplyPendingPrependCompensation(in: scrollView, clearAfterApply: false)

            // Deterministically settle and release prepend lock on the next layout pass (with a single
            // follow-up layout pass only if SwiftUI deferred frame growth by one RunLoop turn),
            // eliminating the 180ms scroll lockout.
            DispatchQueue.main.async { [weak self, weak scrollView] in
                guard let self, let pending = self.pendingPrepend, pending.token == token else { return }
                guard let scrollView, let docView = scrollView.documentView else {
                    self.pendingPrepend = nil
                    self.isRestoringPrepend = false
                    return
                }
                scrollView.layoutSubtreeIfNeeded()
                let heightSettled = docView.frame.height > pending.prevHeight + 1.0
                let anchorSettled: Bool = {
                    guard let key = pending.anchorTurnKey,
                          let rect = self.anchorRegistry?.frame(for: key) else {
                        return false
                    }
                    return rect.height > 0 && rect.minY > pending.anchorPrevMinY + 1.0
                }()
                if heightSettled || anchorSettled {
                    _ = self.tryApplyPendingPrependCompensation(in: scrollView, clearAfterApply: true)
                    self.updateActiveTurnFromCurrentBounds()
                } else {
                    DispatchQueue.main.async { [weak self, weak scrollView] in
                        guard let self, let pending2 = self.pendingPrepend, pending2.token == token else { return }
                        if let scrollView {
                            scrollView.layoutSubtreeIfNeeded()
                            _ = self.tryApplyPendingPrependCompensation(in: scrollView, clearAfterApply: true)
                        } else {
                            self.pendingPrepend = nil
                            self.isRestoringPrepend = false
                        }
                        self.updateActiveTurnFromCurrentBounds()
                    }
                }
            }
        }

        @discardableResult
        private func tryApplyPendingPrependCompensation(
            in scrollView: NSScrollView,
            clearAfterApply: Bool
        ) -> Bool {
            guard let pending = pendingPrepend,
                  let docView = scrollView.documentView else { return false }
            let clipView = scrollView.contentView
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)

            // Prefer exact anchor-turn alignment once `OrbitMacTurnFrameReporter` has reported
            // the post-prepend position (`rect.minY > pending.anchorPrevMinY + 1.0`); fall back
            // to total document-height delta while frame updates are still settling.
            let targetY: CGFloat?
            if let anchorKey = pending.anchorTurnKey,
               let rect = anchorRegistry?.frame(for: anchorKey),
               rect.height > 0,
               rect.minY > pending.anchorPrevMinY + 1.0 {
                let desiredTopY = rect.minY + pending.anchorIntraOffsetY
                let desiredOriginY = geometry.isFlipped
                    ? (geometry.minOriginY + desiredTopY)
                    : (geometry.maxOriginY - desiredTopY)
                let clamped = min(geometry.maxOriginY, max(geometry.minOriginY, desiredOriginY))
                if abs(clamped - clipView.bounds.origin.y) > 0.5 {
                    targetY = clamped
                } else {
                    targetY = nil
                }
            } else {
                let delta = docView.frame.height - pending.prevHeight
                if delta > 1.0 {
                    targetY = geometry.compensatedOriginYAfterPrepend(
                        previousOriginY: pending.prevOriginY,
                        addedHeight: delta
                    )
                } else {
                    targetY = nil
                }
            }

            if let targetY {
                programmaticScrollDepth += 1
                clipView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(clipView)
                programmaticScrollDepth = max(0, programmaticScrollDepth - 1)
                lastKnownContentHeight = docView.frame.height
                lastKnownOriginY = clipView.bounds.origin.y
            }
            if clearAfterApply {
                pendingPrepend = nil
                isRestoringPrepend = false
            }
            return targetY != nil
        }

        private func handleDocumentFrameDidChange() {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }
            if pendingPrepend != nil {
                _ = tryApplyPendingPrependCompensation(in: scrollView, clearAfterApply: false)
                return
            }
            if !initialScrollSettled && lastTurnsCount > 0 && isPinnedToBottom {
                performScrollToBottom(animated: false, allowLayoutPass: false)
                return
            }
            if isPinnedToBottom && !isLiveScrolling && !isRestoringPrepend && !isProgrammaticScroll {
                followBottomForwardIfPinned()
                return
            }
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            lastKnownContentHeight = docView.frame.height
            lastKnownOriginY = geometry.contentOriginY
            publishNearBottom(geometry.isNearBottom)
        }

        private func handleBoundsDidChange() {
            guard !isRestoringPrepend,
                  !isProgrammaticScroll,
                  let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }

            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            let deltaFromLast = geometry.isFlipped
                ? (geometry.contentOriginY - lastKnownOriginY)
                : (lastKnownOriginY - geometry.contentOriginY)
            let hasUpwardWheelIntent: Bool = {
                guard geometry.scrollableHeight > 16,
                      let ev = NSApp?.currentEvent,
                      ev.type == .scrollWheel,
                      ev.window === scrollView.window else {
                    return false
                }
                return ev.scrollingDeltaY > 0.5
            }()
            let movedUpward = deltaFromLast < -1.5 || hasUpwardWheelIntent
            let movedDownward = deltaFromLast > 0.5 && !hasUpwardWheelIntent

            if movedUpward {
                // Unconditionally detach bottom follow on any upward scroll (> 1.5pt or upward scrollWheel),
                // regardless of `distanceFromBottom` — eliminating the sticky 24pt upward-scroll tug-of-war!
                isPinnedToBottom = false
            } else if (movedDownward || geometry.scrollableHeight <= 16) && geometry.isInPinReengageZone {
                isPinnedToBottom = true
            }

            lastKnownContentHeight = docView.frame.height
            lastKnownOriginY = geometry.contentOriginY

            publishNearBottom(geometry.isNearBottom)
            updateActiveTurn(using: geometry)

            if geometry.distanceFromTop > OrbitMacStageLogic.topPaginateThresholdPx + 60 {
                topPaginationLatched = false
            } else if canPaginateTop
                && !topPaginationLatched
                && geometry.shouldTriggerTopPagination(initialScrollSettled: initialScrollSettled) {
                topPaginationLatched = true
                // Snapshot top visible anchor BEFORE triggering pagination so even if frameDidChange
                // arrives before updateNSView, zero-drift prepend compensation has exact geometry.
                prePrependSnapshot = capturePrePrependSnapshot(
                    scrollView: scrollView,
                    docView: docView,
                    token: prependToken
                )
                publishReachedTop()
            }
        }

        private func updateActiveTurnFromCurrentBounds() {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }
            updateActiveTurn(using: makeGeometry(scrollView: scrollView, docView: docView))
        }

        private func updateActiveTurn(using geometry: OrbitMacStageScrollGeometry) {
            guard let anchorRegistry, !orderedTurnKeys.isEmpty else { return }
            let anchorY = geometry.distanceFromTop + min(160, geometry.visibleHeight * 0.25)
            let resolved = OrbitMacStageLogic.resolveActiveVisibleTurnKey(
                framesByKey: anchorRegistry.framesByKey,
                orderedTurnKeys: orderedTurnKeys,
                viewportAnchorY: anchorY
            )
            publishActiveTurn(resolved)

            if orderedTurnKeys.count > 48 {
                let range = resolveVisibleTurnIndexRange(
                    framesByKey: anchorRegistry.framesByKey,
                    orderedTurnKeys: orderedTurnKeys,
                    topY: geometry.distanceFromTop,
                    bottomY: geometry.distanceFromTop + geometry.visibleHeight
                )
                publishVisibleTurnRange(range)
            } else if lastReportedVisibleRange != nil {
                publishVisibleTurnRange(nil)
            }
        }

        private func resolveVisibleTurnIndexRange(
            framesByKey: [String: CGRect],
            orderedTurnKeys: [String],
            topY: CGFloat,
            bottomY: CGFloat
        ) -> ClosedRange<Int>? {
            let count = orderedTurnKeys.count
            guard count > 0, !framesByKey.isEmpty else { return nil }

            // Binary search for first turn with maxY >= topY
            var lo = 0
            var hi = count - 1
            var firstVisible: Int? = nil
            var missing = false
            while lo <= hi {
                let mid = (lo + hi) >> 1
                guard let rect = framesByKey[orderedTurnKeys[mid]] else {
                    missing = true
                    break
                }
                if rect.maxY >= topY {
                    firstVisible = mid
                    hi = mid - 1
                } else {
                    lo = mid + 1
                }
            }
            if !missing, let startIdx = firstVisible {
                var endIdx = startIdx
                var elo = startIdx
                var ehi = count - 1
                while elo <= ehi {
                    let mid = (elo + ehi) >> 1
                    guard let rect = framesByKey[orderedTurnKeys[mid]] else {
                        missing = true
                        break
                    }
                    if rect.minY <= bottomY {
                        endIdx = mid
                        elo = mid + 1
                    } else {
                        ehi = mid - 1
                    }
                }
                if !missing {
                    return startIdx...max(startIdx, endIdx)
                }
            }

            // Linear fallback if some frames haven't been reported yet
            var firstIdx: Int? = nil
            var lastIdx: Int? = nil
            for (idx, key) in orderedTurnKeys.enumerated() {
                guard let rect = framesByKey[key] else { continue }
                if rect.maxY >= topY && rect.minY <= bottomY {
                    if firstIdx == nil { firstIdx = idx }
                    lastIdx = idx
                }
            }
            if let firstIdx, let lastIdx {
                return firstIdx...lastIdx
            }
            return nil
        }
    }
}

// MARK: - Native macOS Floating `⌘F` Find Bar (Loaded + Earlier History FTS5)

struct OrbitMacStageFindBar: View {
    @Binding var query: String
    let focusNonce: Int
    let activeIndex: Int
    let totalMatches: Int
    let unloadedCount: Int
    let isSearchingRemote: Bool
    let isPaginatingToMatch: Bool
    let onStep: (Int) -> Void
    let onClose: () -> Void

    @FocusState private var isFieldFocused: Bool
    @State private var previousFirstResponder: NSResponder? = nil

    init(
        query: Binding<String>,
        focusNonce: Int,
        activeIndex: Int,
        totalMatches: Int,
        unloadedCount: Int = 0,
        isSearchingRemote: Bool = false,
        isPaginatingToMatch: Bool = false,
        onStep: @escaping (Int) -> Void,
        onClose: @escaping () -> Void
    ) {
        self._query = query
        self.focusNonce = focusNonce
        self.activeIndex = activeIndex
        self.totalMatches = totalMatches
        self.unloadedCount = unloadedCount
        self.isSearchingRemote = isSearchingRemote
        self.isPaginatingToMatch = isPaginatingToMatch
        self.onStep = onStep
        self.onClose = onClose
    }

    private var counterLabel: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if totalMatches == 0 {
            return isSearchingRemote ? OrbitL10n.tr("Searching…") : OrbitL10n.tr("0 of 0")
        }
        let displayPos = min(max(activeIndex, 0) + 1, totalMatches)
        if unloadedCount > 0 {
            return OrbitL10n.fmt("%d of %d (%d in earlier history)", displayPos, totalMatches, unloadedCount)
        }
        return OrbitL10n.fmt("%d of %d", displayPos, totalMatches)
    }

    var body: some View {
        HStack(spacing: 6) {
            if isSearchingRemote || isPaginatingToMatch {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .frame(width: 13, height: 13)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }

            TextField(OrbitL10n.tr("Find in conversation…"), text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($isFieldFocused)
                .onSubmit {
                    let shiftPressed = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                    onStep(shiftPressed ? -1 : 1)
                }
                .onKeyPress(.upArrow) {
                    guard totalMatches > 0 else { return .ignored }
                    onStep(-1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    guard totalMatches > 0 else { return .ignored }
                    onStep(1)
                    return .handled
                }
                .onKeyPress(.escape) {
                    closeAndRestoreFocus()
                    return .handled
                }
                .onExitCommand {
                    closeAndRestoreFocus()
                }
                .frame(minWidth: 160, maxWidth: 210)

            if !counterLabel.isEmpty {
                Text(counterLabel)
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(
                        (totalMatches == 0 && !isSearchingRemote)
                            ? Color(nsColor: .systemRed)
                            : Color(nsColor: .secondaryLabelColor)
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.6))
                .frame(width: 0.5, height: 14)

            Button {
                onStep(-1)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(totalMatches == 0 || isPaginatingToMatch)
            .help(OrbitL10n.tr("Previous match"))

            Button {
                onStep(1)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(totalMatches == 0 || isPaginatingToMatch)
            .help(OrbitL10n.tr("Next match"))

            Button {
                closeAndRestoreFocus()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Close"))
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .orbitLiquidGlassSurface(cornerRadius: 12)
        .onAppear {
            if previousFirstResponder == nil {
                previousFirstResponder = NSApp.keyWindow?.firstResponder
            }
            isFieldFocused = true
        }
        .onChange(of: focusNonce) { _, _ in
            isFieldFocused = true
        }
    }

    private func closeAndRestoreFocus() {
        let responderToRestore = previousFirstResponder
        previousFirstResponder = nil
        onClose()
        if let responderToRestore {
            DispatchQueue.main.async {
                NSApp.keyWindow?.makeFirstResponder(responderToRestore)
            }
        }
    }
}
