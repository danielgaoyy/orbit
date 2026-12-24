import AppKit
import OrbitAppleDesign
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Reusable Native macOS Conversation Stream View (Main Stage + Subagent/Peer Parity)

struct OrbitMacStageConversationView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var controller: OrbitMacStageConversationController
    let explicitScope: OrbitSessionScopeKey?
    let compactMode: Bool
    let mountsInlineDecisionsDeck: Bool
    let hasFloatingBottomDock: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var rewindState: OrbitStageRewindSheetState
    @State private var actionRouter: OrbitMacStageActionRouter
    @State private var clearHighlightTask: Task<Void, Never>?
    @State private var turnAnchorRegistry = OrbitMacStageTurnAnchorRegistry()
    @State private var isPaginatingJump: Bool = false
    @State private var progressiveMountState: (scopeKey: String, startIndex: Int)? = nil

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        controller: OrbitMacStageConversationController,
        explicitScope: OrbitSessionScopeKey? = nil,
        compactMode: Bool = false,
        mountsInlineDecisionsDeck: Bool = false,
        hasFloatingBottomDock: Bool = false
    ) {
        self.store = store
        self.preferences = preferences
        self.controller = controller
        self.explicitScope = explicitScope
        self.compactMode = compactMode
        self.mountsInlineDecisionsDeck = mountsInlineDecisionsDeck
        self.hasFloatingBottomDock = hasFloatingBottomDock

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
            onOpenMedia: { [weak store, explicitScope] pathOrUrl, alt, mediaKind in
                let resolvedCwd = explicitScope.flatMap { sc in
                    store?.resolvedConversationCwd(hostId: sc.hostId, agentId: sc.agentId)
                }
                store?.openMediaPreview(
                    pathOrUrl: pathOrUrl,
                    alt: alt,
                    mediaKind: mediaKind,
                    hostId: explicitScope?.hostId,
                    cwd: resolvedCwd
                )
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
            onRequestFork: compactMode ? nil : { [weak store, explicitScope] upToSeq, worktree in
                guard let store else { return }
                Self.forkSession(in: store, explicitScope: explicitScope, upToSeq: upToSeq, worktree: worktree)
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
        if let sc = explicitScope,
           !sc.isDraftScope,
           let scopedCwd = store.resolvedConversationCwd(hostId: sc.hostId, agentId: sc.agentId),
           !scopedCwd.isEmpty {
            return scopedCwd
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

    /// Scopes git-worktree fork availability strictly to `explicitScope` when set so remote/scoped
    /// panes never inherit Main Stage's `store.activeRepoIsGit`.
    private var canForkWorktree: Bool {
        if let branch = effectiveAgent?.worktreeBranch, !branch.isEmpty {
            return true
        }
        if let scope = explicitScope, scope != store.activeScope {
            let cwd = effectiveCwd
            guard !cwd.isEmpty, cwd != "~" else { return false }
            let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: scope.hostId, cwd: cwd)
            let staged = store.workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? false
            let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                hostId: scope.hostId,
                cwd: cwd,
                staged: staged
            )
            return store.workbench.gitReviewByModeKey[modeKey]?.isGitRepo ?? false
        }
        return store.activeRepoIsGit
    }

    var body: some View {
        let _ = OrbitLocalizationState.shared.revision
        let palette = preferences.resolvedPalette(for: colorScheme)
        let density = preferences.density
        let maxColumnWidth = compactMode ? 680.0 : density.stageMaxReadingWidth
        let horizontalInset: CGFloat = compactMode ? 14 : 34
        let scopeKey = effectiveScope?.storageKey ?? "__none__"
        let rawTurns = turns
        let currentTurns: [FfiStageTurn] = {
            let hasSuppressedTurn = rawTurns.contains { OrbitMacStageLogic.isSuppressedEmptyStageTurn($0) }
            guard hasSuppressedTurn else { return rawTurns }
            return rawTurns.filter { !OrbitMacStageLogic.isSuppressedEmptyStageTurn($0) }
        }()
        let didFilterSuppressedTurns = currentTurns.count != rawTurns.count
        let filteredTurnIndexByKey: [String: Int]? = didFilterSuppressedTurns
            ? Dictionary(uniqueKeysWithValues: currentTurns.enumerated().map { ($0.element.key, $0.offset) })
            : nil
        let indexOfVisibleTurnKey: (String) -> Int? = { key in
            if let filteredTurnIndexByKey {
                return filteredTurnIndexByKey[key]
            }
            return stageStore?.turnIndex(forKey: key)
                ?? currentTurns.firstIndex(where: { $0.key == key })
        }
        let lastTurnKey = currentTurns.last?.key
        let activeHighlightQuery = controller.effectiveHighlightQuery
        let matchingFindKeys = controller.matchingFindTurnKeys
        let agentId = effectiveScope?.agentId ?? ""
        let isPersonalAgent = effectiveAgent?.isPersonalRouter ?? (explicitScope == nil ? store.isActiveSessionPersonalRouter : false)
        let hasParentAgent = (effectiveAgent?.parentAgentId?.isEmpty == false)
        let stageInsights = stageStore?.insights
        let hasPlanSteps = !(stageInsights?.planSteps.isEmpty ?? true)
        let stageSubagents = stageInsights?.subagents ?? []
        // O(1) pre-stripped identity snapshot cached on `OrbitStageStore` (rebuilt strictly when
        // `insights` mutates, never allocated per 32ms streaming tick).
        let stableSubagentIdentities: [FfiSessionSubagentEntry] = stageStore?.cachedStableSubagentIdentities ?? []
        let foregroundRunning = isForegroundRunning
        let isAwaitingPermission = effectiveAgent?.isAwaitingPermission == true
        let hasPendingDecisions = !(stageStore?.pendingPermissions.isEmpty ?? true)
            || !(stageStore?.pendingQuestions.isEmpty ?? true)
        let activeTurnKey = stageStore?.activeTurnKey
        let isAwaitingStaleRefresh = stageStore?.isAwaitingStaleRefresh ?? false
        let stageBackgroundTasks = stageInsights?.backgroundTasks ?? []
        let hasLiveNonTimerBgTasks = stageBackgroundTasks.contains {
            $0.status == .running && !OrbitMacStageOverviewLogic.isTimerBackgroundTask($0)
        }
        let hasLiveSubagentsInStage = stageSubagents.contains {
            $0.status == .running
        } || (effectiveAgent?.hasRunningSubagents == true)
        let isOnlyArmedTimers = (effectiveAgent?.hasArmedTimers == true)
            && !hasLiveNonTimerBgTasks
            && !hasLiveSubagentsInStage
            && (effectiveAgent?.hasBackgroundTasks != true)
            && (effectiveAgent?.hasRunningSubagents != true)
        let hasAuthoritativeEmptyLiveBg = !stageBackgroundTasks.isEmpty && !hasLiveNonTimerBgTasks && !hasLiveSubagentsInStage
        let hasLiveBgFallback = !isOnlyArmedTimers && !hasAuthoritativeEmptyLiveBg && (
            effectiveAgent?.isBackgroundWaiting == true
                || effectiveAgent?.hasBackgroundTasks == true
        )
        let lastTurnLifecyclePhase = OrbitMacStageLogic.resolveTurnLifecyclePhase(
            isLastTurn: true,
            isForegroundRunning: foregroundRunning,
            hasLiveNonTimerBackgroundTasks: hasLiveNonTimerBgTasks,
            hasLiveSubagents: hasLiveSubagentsInStage,
            isAgentBackgroundWaitingFallback: hasLiveBgFallback
        )
        let isWaitingOnlyOnBackgroundTasks = (lastTurnLifecyclePhase == .awaitingAsyncWork)
        let foregroundPhase = effectiveAgent?.foregroundPhase
        let allowForkWorktree = canForkWorktree
        let resolvedCwd = effectiveCwd
        let widthBucket = OrbitStageTurnHeightCache.widthBucket(for: maxColumnWidth)
        let fontBucket = OrbitStageTurnHeightCache.fontBucket(for: density)
        let totalTopLevelSegments = compactMode ? 0 : Self.totalTopLevelSegmentCount(for: currentTurns)
        let hasHeavyMultiSegmentTranscript = !compactMode
            && currentTurns.count >= 4
            && totalTopLevelSegments > Self.heavyTranscriptSegmentThreshold
        let shouldWindowLongTranscript = !compactMode && (
            currentTurns.count > Self.longTranscriptWindowThreshold
                || hasHeavyMultiSegmentTranscript
        )
        let needsProgressiveTailMount = !compactMode && currentTurns.count > Self.windowingTurnThreshold
        let activeProgressiveStart: Int? = {
            guard needsProgressiveTailMount, !shouldWindowLongTranscript else { return nil }
            if let state = progressiveMountState, state.scopeKey == scopeKey {
                return state.startIndex
            }
            return nil
        }()
        // CRITICAL 120Hz SCROLL ISOLATION:
        // Never observe `controller.isNearBottom` when `shouldWindowLongTranscript` is active so
        // crossing the 96pt Jump-to-Bottom threshold triggers 0 body evals and 0 turn-mount bursts!
        let needsNearBottomObservation = needsProgressiveTailMount
            && !shouldWindowLongTranscript
            && (activeProgressiveStart ?? 1) > 0
        let isRestingAtBottom = needsNearBottomObservation ? controller.isNearBottom : true
        let shouldComputePlaceholders = shouldWindowLongTranscript
            || (needsProgressiveTailMount && (activeProgressiveStart ?? 1) > 0)
        let placeholderHeights: [CGFloat] = {
            guard shouldComputePlaceholders else { return [] }
            var heights: [CGFloat] = []
            heights.reserveCapacity(currentTurns.count)
            for turn in currentTurns {
                if let liveHeight = turnAnchorRegistry.frame(for: turn.key)?.height, liveHeight > 1.0 {
                    heights.append(liveHeight)
                } else if let cached = OrbitStageTurnHeightCache.shared.peek(
                    scopeKey: scopeKey,
                    turnKey: turn.key,
                    turnVersion: stageStore?.turnVersion(for: turn.key) ?? 0,
                    widthBucket: widthBucket,
                    fontBucket: fontBucket
                ) {
                    heights.append(cached)
                } else {
                    heights.append(
                        OrbitMacStageLogic.estimateTurnHeight(
                            turn: turn,
                            columnWidth: maxColumnWidth,
                            density: density
                        )
                    )
                }
            }
            return heights
        }()
        let initialTailStartIndex: Int = shouldComputePlaceholders
            ? Self.resolveInitialTailStartIndex(
                turnHeights: placeholderHeights,
                minTurns: hasHeavyMultiSegmentTranscript
                    ? Self.heavyTranscriptInitialTailMinTurns
                    : Self.initialTailMinimumTurns
            )
            : 0
        let effectiveTailStartIndex: Int = {
            if shouldWindowLongTranscript {
                return initialTailStartIndex
            }
            guard needsProgressiveTailMount else { return 0 }
            // Once the user scrolls up or prepends older history, keep all turns in the <=20 range
            // mounted so prepending never collapses visible top turns back into tail placeholders.
            if !isRestingAtBottom || (stageStore?.prependCommitVersion ?? 0) > 0 {
                return 0
            }
            if let explicitStart = activeProgressiveStart {
                return max(0, min(explicitStart, initialTailStartIndex))
            }
            return initialTailStartIndex
        }()
        let shouldWindowTurns = shouldWindowLongTranscript || (needsProgressiveTailMount && effectiveTailStartIndex > 0)
        let jumpTargetWindowRange: ClosedRange<Int>? = {
            guard shouldWindowTurns,
                  let jumpKey = controller.scrollToTurnKey,
                  !jumpKey.isEmpty,
                  let jumpIdx = indexOfVisibleTurnKey(jumpKey) else {
                return nil
            }
            let lower = max(0, jumpIdx - Self.scrollingOverscanAbove)
            let upper = min(currentTurns.count - 1, jumpIdx + Self.scrollingOverscanBelow)
            return lower <= upper ? (lower...upper) : nil
        }()
        // CRITICAL 120Hz SCROLL ISOLATION:
        // Never read `controller.activeVisibleTurnKey` (which updates at 10Hz during scroll) unless
        // `shouldWindowLongTranscript` is active AND `controller.visibleTurnWindow` is still nil.
        // Otherwise every turn crossing triggers a full `OrbitMacStageConversationView.body` diff!
        let mountedWindowRange: ClosedRange<Int>? = {
            guard shouldWindowLongTranscript else { return nil }
            let effectiveWindow: OrbitVisibleTurnWindow? = {
                if let explicit = controller.visibleTurnWindow {
                    return explicit
                }
                if let activeKey = controller.activeVisibleTurnKey, !activeKey.isEmpty {
                    return OrbitVisibleTurnWindow(firstKey: activeKey, lastKey: activeKey)
                }
                return nil
            }()
            // Keep steady overscan decoupled from `isNearBottom` so crossing 96pt (Jump-to-Bottom
            // appearing) never bursts extra historical turns mid-flick. Heavy multi-segment threads
            // use a tighter turn overscan (2/2) so upward scrolling trickles segments smoothly.
            return Self.resolveMountedWindowRange(
                visibleTurnWindow: effectiveWindow,
                turnCount: currentTurns.count,
                overscanAbove: hasHeavyMultiSegmentTranscript
                    ? Self.heavyTranscriptOverscanAbove
                    : Self.restingBottomOverscanAbove,
                overscanBelow: hasHeavyMultiSegmentTranscript
                    ? Self.heavyTranscriptOverscanBelow
                    : Self.restingBottomOverscanBelow,
                indexOfKey: indexOfVisibleTurnKey
            ) ?? jumpTargetWindowRange
        }()

        // O(1) short-circuit when no mounted turn contains subagent steps, agent messages, or embeds.
        let anyMountedTurnNeedsLiveSubagents: Bool = {
            if let stageStore,
               stageStore.subagentBearingTurnKeys.isEmpty,
               stageStore.inlineAgentEmbedTurnKeys.isEmpty {
                return false
            }
            return currentTurns.enumerated().contains { idx, turn in
                let isHighlighted = controller.highlightedTurnKey == turn.key
                let isJumpTarget = controller.scrollToTurnKey == turn.key
                let inWindow = Self.isTurnWithinMountedWindow(
                    index: idx,
                    totalCount: currentTurns.count,
                    shouldWindowTurns: shouldWindowTurns,
                    isNearBottom: isRestingAtBottom,
                    initialTailStartIndex: effectiveTailStartIndex,
                    mountedWindowRange: mountedWindowRange,
                    isHighlighted: isHighlighted,
                    isJumpTarget: isJumpTarget || (jumpTargetWindowRange?.contains(idx) == true)
                )
                guard inWindow else { return false }
                let hasSubagent = stageStore?.turnNeedsLiveSubagents(for: turn.key) ?? Self.turnNeedsLiveSubagents(turn)
                let hasEmbed = stageStore?.turnHasInlineAgentEmbed(for: turn.key) ?? Self.turnHasInlineAgentEmbed(turn)
                return hasSubagent || hasEmbed
            }
        }()

        // Always project the authoritative live subagent roster for subagent-bearing turns so
        // Stage step rows, agent cards, wait chips, and `<agent-embed>` cards share the EXACT
        // same avatar character AND real live status as Overview (never stale or mismatched).
        let sharedLiveSubagents: [OrbitOverviewSubagentItem] = {
            guard anyMountedTurnNeedsLiveSubagents,
                  let scope = effectiveScope else {
                return []
            }
            return OrbitMacStageOverviewLogic.collectSubagents(
                hostId: scope.hostId,
                parentAgentId: scope.agentId,
                hostDetailsById: store.fleet.hostDetailsById,
                hostsById: store.fleet.hostsById,
                insightsSubagents: stageSubagents,
                archivedProviderSubagentKeys: store.ui.archivedProviderSubagentKeys,
                backgroundTasks: stageInsights?.backgroundTasks ?? [],
                fleetSnapshotToken: store.fleet.snapshotToken
            )
        }()

        let hasLeadingBanner: Bool = (!compactMode && isPersonalAgent)
            || (!compactMode && effectiveScope != nil && (effectiveAgent?.forkedFromAgentId?.isEmpty == false))
        let canForkTurn = actionRouter.onRequestFork != nil
        let turnTopGaps: [CGFloat] = {
            guard !currentTurns.isEmpty else { return [] }
            var gaps: [CGFloat] = []
            gaps.reserveCapacity(currentTurns.count)
            var prevHasFooter: Bool?
            let lastIdx = currentTurns.count - 1
            for (idx, turn) in currentTurns.enumerated() {
                if idx == 0 {
                    gaps.append(hasLeadingBanner ? (compactMode ? 14 : 18) : 0)
                } else {
                    gaps.append(
                        OrbitMacStageLogic.turnTopGapPt(
                            turn: turn,
                            previousHasFooter: prevHasFooter,
                            compactMode: compactMode
                        )
                    )
                }
                guard idx < lastIdx else { break }
                let isActive = OrbitMacStageLogic.isTurnLiveActive(
                    turnKey: turn.key,
                    isLastTurn: false,
                    activeTurnKey: activeTurnKey,
                    isForegroundRunning: foregroundRunning,
                    isAwaitingPermission: isAwaitingPermission,
                    hasPendingDecisions: hasPendingDecisions
                )
                prevHasFooter = OrbitMacStageLogic.turnHasFooter(
                    turn: turn,
                    isTurnActive: isActive,
                    isLastTurn: false,
                    canFork: canForkTurn,
                    lifecyclePhase: .settled
                )
            }
            return gaps
        }()
        let isLastTurnStreamingWithoutFooter = !compactMode && !currentTurns.isEmpty && foregroundRunning

        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                palette.canvas
                    .ignoresSafeArea()

                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
                            // Isolated child View reads `stageStore.revision` / `latestSeq` in its own body
                            // so 32ms streaming ticks never force a top-level re-evaluation of the outer stream container.
                            OrbitMacStageScrollObserverBridge(
                                store: store,
                                preferences: preferences,
                                stageStore: stageStore,
                                controller: controller,
                                scopeKey: scopeKey,
                                compactMode: compactMode,
                                isTurnWindowingActive: shouldWindowTurns,
                                visibleTurnsOverride: didFilterSuppressedTurns ? currentTurns : nil,
                                anchorRegistry: turnAnchorRegistry,
                                onFallbackScrollToTurn: { key in
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        proxy.scrollTo(key, anchor: .top)
                                    }
                                }
                            )
                            .frame(height: 0)

                            VStack(alignment: .leading, spacing: 0) {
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
                                    .padding(.top, isPersonalAgent ? 14 : 0)
                                }

                                ForEach(Array(currentTurns.enumerated()), id: \.element.key) { idx, turn in
                                    let isLast = turn.key == lastTurnKey
                                    let isActive = OrbitMacStageLogic.isTurnLiveActive(
                                        turnKey: turn.key,
                                        isLastTurn: isLast,
                                        activeTurnKey: activeTurnKey,
                                        isForegroundRunning: foregroundRunning,
                                        isAwaitingPermission: isAwaitingPermission,
                                        hasPendingDecisions: hasPendingDecisions
                                    )
                                    let isHighlighted = controller.highlightedTurnKey == turn.key
                                    let isJumpTarget = controller.scrollToTurnKey == turn.key
                                    let isWithinMountedWindow = Self.isTurnWithinMountedWindow(
                                        index: idx,
                                        totalCount: currentTurns.count,
                                        shouldWindowTurns: shouldWindowTurns,
                                        isNearBottom: isRestingAtBottom,
                                        initialTailStartIndex: effectiveTailStartIndex,
                                        mountedWindowRange: mountedWindowRange,
                                        isHighlighted: isHighlighted,
                                        isJumpTarget: isJumpTarget || (jumpTargetWindowRange?.contains(idx) == true)
                                    )
                                    let collapsedHeight: CGFloat? = (!isWithinMountedWindow && idx < placeholderHeights.count)
                                        ? placeholderHeights[idx]
                                        : nil
                                    let turnHighlightQuery = (!activeHighlightQuery.isEmpty && matchingFindKeys.contains(turn.key))
                                        ? activeHighlightQuery
                                        : ""
                                    let needsLiveSubagents = collapsedHeight == nil && (
                                        (stageStore?.turnNeedsLiveSubagents(for: turn.key)
                                            ?? Self.turnNeedsLiveSubagents(turn))
                                            || (stageStore?.turnHasInlineAgentEmbed(for: turn.key)
                                                ?? Self.turnHasInlineAgentEmbed(turn))
                                    )
                                    let needsMutableSubagentEntries = needsLiveSubagents
                                    let turnVersion = stageStore?.turnVersion(for: turn.key) ?? 0
                                    let topGap = idx < turnTopGaps.count ? turnTopGaps[idx] : 0

                                    OrbitMacStageUnifiedTurnRow(
                                        scopeKey: scopeKey,
                                        widthBucket: widthBucket,
                                        fontBucket: fontBucket,
                                        turn: turn,
                                        turnVersion: turnVersion,
                                        topGap: topGap,
                                        collapsedHeight: collapsedHeight,
                                        anchorRegistry: turnAnchorRegistry,
                                        cwd: resolvedCwd,
                                        density: density,
                                        isTurnActive: isActive,
                                        isLastTurn: isLast,
                                        isHighlighted: isHighlighted,
                                        canForkWorktree: allowForkWorktree,
                                        highlightQuery: turnHighlightQuery,
                                        router: actionRouter,
                                        agentId: agentId,
                                        stepDisplayMode: preferences.stepDisplayMode,
                                        isPersonalAgent: isPersonalAgent,
                                        hasParentAgent: hasParentAgent,
                                        hasPlanSteps: hasPlanSteps,
                                        isWaitingOnlyOnBackgroundTasks: isLast && isWaitingOnlyOnBackgroundTasks,
                                        isAwaitingStaleRefresh: isAwaitingStaleRefresh,
                                        lifecyclePhase: isLast ? lastTurnLifecyclePhase : .settled,
                                        foregroundPhase: isActive ? foregroundPhase : nil,
                                        liveSubagents: needsLiveSubagents ? sharedLiveSubagents : [],
                                        subagentEntries: needsMutableSubagentEntries ? stageSubagents : stableSubagentIdentities
                                    )
                                    .equatable()
                                }
                            }
                            .id(scopeKey)
                            .frame(maxWidth: maxColumnWidth, alignment: .leading)
                            .frame(maxWidth: .infinity)
                            .modifier(
                                OrbitMacStageTrailingReservePadding(
                                    controller: controller,
                                    baseLeading: horizontalInset,
                                    baseTrailing: horizontalInset,
                                    compactMode: compactMode
                                )
                            )
                            .padding(.top, compactMode ? 14 : 20)

                            OrbitMacStageBottomSpacer(
                                controller: controller,
                                compactMode: compactMode,
                                hasFloatingBottomDock: hasFloatingBottomDock,
                                isLastTurnStreamingWithoutFooter: isLastTurnStreamingWithoutFooter
                            )
                        }
                        .coordinateSpace(name: OrbitMacTurnFrameReporter.coordinateSpaceName)
                    }
                    .orbitGlassScrollEdgeEffect(.top)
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
                        actionRouter.explicitCwd = resolvedCwd
                    }
                    .onChange(of: scopeKey) { _, _ in
                        actionRouter.explicitScope = effectiveScope
                        actionRouter.explicitCwd = resolvedCwd
                        turnAnchorRegistry.removeAll()
                        progressiveMountState = nil
                        controller.isNearBottom = true
                        controller.visibleTurnWindow = nil
                        controller.activeVisibleTurnKey = currentTurns.last?.key
                        isPaginatingJump = false
                    }
                    .onChange(of: resolvedCwd) { _, nextCwd in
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

                if (!compactMode || hasFloatingBottomDock) && !currentTurns.isEmpty {
                    OrbitMacStageBottomFadeMaskOverlay(controller: controller, canvasColor: palette.canvas)
                }

                if let scope = effectiveScope, currentTurns.isEmpty {
                    OrbitMacStageWithOverviewReserve(controller: controller, compactMode: compactMode) { trailingReserve in
                        OrbitMacStageRewoundEmptyOverlay(
                            store: store,
                            scopeKey: scope.storageKey,
                            cwd: resolvedCwd,
                            gitBranch: effectiveGitBranch,
                            trailingReserve: trailingReserve,
                            palette: palette
                        )
                    }
                }

                if let scope = effectiveScope {
                    OrbitMacStageWithOverviewReserve(controller: controller, compactMode: compactMode) { trailingReserve in
                        OrbitMacStageSlowHydrationOverlay(
                            store: store,
                            stageStore: stageStore,
                            scopeKey: scope.storageKey,
                            hasKnownHistory: (effectiveAgent?.latestSeq ?? 0) > 0,
                            hasTurns: !currentTurns.isEmpty,
                            trailingReserve: trailingReserve
                        )
                    }
                }

                if let stageStore {
                    OrbitMacStageTopPaginationOverlay(
                        stageStore: stageStore,
                        controller: controller,
                        isPaginatingJump: isPaginatingJump,
                        compactMode: compactMode
                    )
                }

                OrbitMacStageJumpToLatestOverlay(
                    controller: controller,
                    stageStore: stageStore,
                    compactMode: compactMode,
                    hasFloatingBottomDock: hasFloatingBottomDock
                )

                if !compactMode {
                    OrbitMacStageFindOverlay(
                        store: store,
                        controller: controller,
                        stageStore: stageStore,
                        scope: effectiveScope
                    )

                    OrbitMacStageWithOverviewReserve(controller: controller, compactMode: compactMode) { trailingReserve in
                        OrbitMacStageFileDropOverlay(
                            store: store,
                            trailingReserve: trailingReserve
                        )
                    }
                }
            }
            .overlay(alignment: .bottom) {
                // Only mount inline floating dock when NOT hosted inside `OrbitStageContainerViewController`
                // (`OrbitStageBottomDockView` already unifies LiveStall + Failover + PendingDecisions + bottomDockInset).
                if !compactMode && mountsInlineDecisionsDeck, let scope = effectiveScope {
                    OrbitMacStageWithOverviewReserve(controller: controller, compactMode: compactMode) { trailingReserve in
                        OrbitMacStageFloatingDockOverlay(
                            store: store,
                            preferences: preferences,
                            controller: controller,
                            stageStore: stageStore,
                            scope: scope,
                            maxColumnWidth: maxColumnWidth,
                            horizontalInset: horizontalInset,
                            trailingReserve: trailingReserve,
                            includePendingDecisions: true
                        )
                    }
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

            if compactMode && !hasFloatingBottomDock, let scope = effectiveScope {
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
        .onChange(of: currentTurns.count) { oldCount, newCount in
            // If an active conversation grows across `windowingTurnThreshold` (e.g. 8 -> 9 turns)
            // during live chat, all earlier turns are already mounted — mark progressive backfill
            // complete so turns 0..N never collapse back into placeholders mid-session.
            if !compactMode,
               !shouldWindowLongTranscript,
               oldCount > 0,
               oldCount <= Self.windowingTurnThreshold,
               newCount > Self.windowingTurnThreshold,
               progressiveMountState?.scopeKey != scopeKey {
                progressiveMountState = (scopeKey: scopeKey, startIndex: 0)
            }
        }
        .task(id: "\(scopeKey)::\(needsProgressiveTailMount && !shouldWindowLongTranscript)") {
            guard !compactMode,
                  !shouldWindowLongTranscript,
                  needsProgressiveTailMount,
                  effectiveTailStartIndex > 0 else {
                return
            }
            let targetScope = scopeKey
            var nextStart = effectiveTailStartIndex
            do {
                try await Task.sleep(nanoseconds: Self.progressiveBackfillInitialDelayNs)
            } catch {
                return
            }
            while nextStart > 0 && !Task.isCancelled {
                guard effectiveScope?.storageKey ?? "__none__" == targetScope else { return }
                if let current = progressiveMountState, current.scopeKey == targetScope, current.startIndex <= 0 {
                    return
                }
                if OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    do {
                        try await Task.sleep(nanoseconds: 24_000_000)
                    } catch {
                        return
                    }
                    continue
                }
                nextStart = max(0, nextStart - Self.progressiveBackfillBatchSize)
                progressiveMountState = (scopeKey: targetScope, startIndex: nextStart)
                guard nextStart > 0 else { break }
                do {
                    try await Task.sleep(nanoseconds: Self.progressiveBackfillStepDelayNs)
                } catch {
                    return
                }
            }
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
            await Self.yieldForNextLayoutPass()
            guard !Task.isCancelled else { return }
        }

        if let matchKey = Self.resolveTurnKey(forSeq: target.targetSeq, in: stageStore.turns) {
            controller.requestScrollToTurn(matchKey, highlight: target.highlight)
        }
        store.ui.clearPendingJump(matching: target.nonce)
    }

    @MainActor
    static func yieldForNextLayoutPass() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    private static func forkSession(
        in store: OrbitMacAppStore,
        explicitScope: OrbitSessionScopeKey?,
        upToSeq: UInt64?,
        worktree: Bool
    ) {
        guard let scope = explicitScope, scope != store.activeScope else {
            store.forkActiveSession(upToSeq: upToSeq, worktree: worktree)
            return
        }
        guard !scope.isDraftScope, let core = store.session?.core else { return }
        Task { @MainActor [weak store] in
            do {
                let result: FfiForkAgentResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.forkAgentRequest(
                        req: FfiForkAgentRequest(
                            hostId: scope.hostId,
                            sourceAgentId: scope.agentId,
                            upToSeq: upToSeq,
                            worktree: worktree,
                            branch: nil,
                            baseRef: nil,
                            title: nil,
                            initialPrompt: nil
                        )
                    )
                }
                guard let store, store.session != nil else { return }
                await store.refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                await store.fleet.refreshSidebar(core: core)
                store.selectSession(hostId: scope.hostId, agentId: result.agent.agentId)
                store.showToast(OrbitL10n.tr("Forked conversation"))
            } catch {
                store?.lastActionError = error.localizedDescription
                store?.showToast(error.localizedDescription)
            }
        }
    }

    static let windowingTurnThreshold: Int = 8
    /// Collapse far-off-screen turns to exact-height `Color.clear` placeholders above 20 turns so
    /// Liquid Glass user prompt bubbles stay bounded to the visible + overscan window instead of
    /// allocating dozens of simultaneous off-screen `CABackdropLayer`s.
    static let longTranscriptWindowThreshold: Int = 20
    /// Segment-aware windowing threshold: multi-turn transcripts with interleaved agent work and
    /// > 16 top-level segments (even when `turns.count <= 8`) activate viewport-driven windowing
    /// so switching conversations mounts only the bottom ~1.5 viewports on Frame 0.
    static let heavyTranscriptSegmentThreshold: Int = 16
    static let heavyTranscriptInitialTailMinTurns: Int = 1
    static let heavyTranscriptOverscanAbove: Int = 2
    static let heavyTranscriptOverscanBelow: Int = 2
    static let initialTailMinimumTurns: Int = 4
    static let initialTailMaximumTurns: Int = 12
    static let initialTailTargetHeightPt: CGFloat = 1_600
    static let progressiveBackfillInitialDelayNs: UInt64 = 45_000_000
    static let progressiveBackfillStepDelayNs: UInt64 = 16_000_000
    static let progressiveBackfillBatchSize: Int = 6
    static let restingBottomOverscanAbove: Int = 6
    static let restingBottomOverscanBelow: Int = 6
    static let scrollingOverscanAbove: Int = 10
    static let scrollingOverscanBelow: Int = 10

    /// Zero-allocation O(turns) sum of top-level renderable segments across a conversation.
    static func totalTopLevelSegmentCount(for turns: [FfiStageTurn]) -> Int {
        var total = 0
        for turn in turns {
            if let display = turn.displaySegments, !display.isEmpty {
                total += display.count
            } else if !turn.liveSegments.isEmpty {
                total += turn.liveSegments.count
            } else {
                if !turn.foldedSteps.isEmpty { total += 1 }
                total += turn.compactions.count + turn.notices.count
                if turn.terminalReply != nil || turn.lastAssistantReply != nil { total += 1 }
            }
        }
        return total
    }

    /// Computes the earliest turn index to mount on Frame 0 of a conversation switch by accumulating
    /// cached/estimated heights from the bottom until covering at least `targetHeight` (~2 viewports),
    /// bounded to `minTurns...maxTurns` so rich conversations mount only 4–6 turns instead of 24–40+.
    static func resolveInitialTailStartIndex(
        turnHeights: [CGFloat],
        targetHeight: CGFloat = initialTailTargetHeightPt,
        minTurns: Int = initialTailMinimumTurns,
        maxTurns: Int = initialTailMaximumTurns
    ) -> Int {
        let count = turnHeights.count
        guard count > minTurns else { return 0 }
        let safeMax = max(minTurns, min(maxTurns, count))
        var accumulated: CGFloat = 0
        var mounted = 0
        var idx = count - 1
        while idx >= 0 && mounted < safeMax {
            accumulated += max(44, turnHeights[idx])
            mounted += 1
            if mounted >= minTurns && accumulated >= targetHeight {
                break
            }
            idx -= 1
        }
        return max(0, count - mounted)
    }

    static func resolveMountedWindowRange(
        visibleTurnWindow: OrbitVisibleTurnWindow?,
        turnCount: Int,
        overscanAbove: Int = scrollingOverscanAbove,
        overscanBelow: Int = scrollingOverscanBelow,
        indexOfKey: (String) -> Int?
    ) -> ClosedRange<Int>? {
        guard turnCount > 0, let window = visibleTurnWindow else { return nil }
        let firstIdx = indexOfKey(window.firstKey)
        let lastIdx = indexOfKey(window.lastKey)
        guard let loAnchor = firstIdx ?? lastIdx,
              let hiAnchor = lastIdx ?? firstIdx else {
            return nil
        }
        let lower = max(0, min(loAnchor, hiAnchor) - max(0, overscanAbove))
        let upper = min(turnCount - 1, max(loAnchor, hiAnchor) + max(0, overscanBelow))
        return lower <= upper ? (lower...upper) : nil
    }

    static func isTurnWithinMountedWindow(
        index: Int,
        totalCount: Int,
        shouldWindowTurns: Bool,
        isNearBottom: Bool,
        initialTailStartIndex: Int,
        mountedWindowRange: ClosedRange<Int>?,
        isHighlighted: Bool,
        isJumpTarget: Bool
    ) -> Bool {
        guard shouldWindowTurns else { return true }
        if isHighlighted || isJumpTarget {
            return true
        }
        if let mountedWindowRange {
            if mountedWindowRange.contains(index) {
                return true
            }
            return isNearBottom && index >= initialTailStartIndex
        }
        return index >= initialTailStartIndex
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

    static func turnHasInlineAgentEmbed(_ turn: FfiStageTurn) -> Bool {
        for seg in OrbitMacStageLogic.resolvedSegments(for: turn) {
            if case let .assistantMessage(_, item) = seg,
               case let .assistantMessage(_, _, text, _, _, _) = item,
               text.contains("<"),
               text.range(of: "<agent-embed", options: .caseInsensitive) != nil {
                return true
            }
        }
        return false
    }

    static func turnNeedsLiveSubagents(_ turn: FfiStageTurn) -> Bool {
        for seg in OrbitMacStageLogic.resolvedSegments(for: turn) {
            if case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _) = seg {
                for item in items {
                    if case let .toolCall(_, _, _, _, _, detail, _, _, _) = item {
                        switch detail {
                        case .subagent:
                            return true
                        case let .generic(toolName, argumentsJson):
                            if OrbitStageParityLogic.parseWaitAgentsToolCall(
                                toolName: toolName,
                                argumentsJson: argumentsJson
                            ) != nil || OrbitStageParityLogic.classifyGenericSubagentTool(toolName) == .message {
                                return true
                            }
                        default:
                            break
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
            let seq = OrbitMacStageLogic.timelineItemSeq(item)
            if seq > 0 {
                seqs.insert(seq)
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
        var bestKey: String?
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

/// Synchronous lane-reserve `Layout` that reads `syncReserveBox.trailingReserve` directly at
/// layout time so simultaneous AppKit width-constraint updates and Overview reserve switches
/// never suffer a 1-frame `(newWidth, staleReserve)` crush or vertical jump.
private struct OrbitStageLaneReserveLayout: Layout {
    let baseLeading: CGFloat
    let baseTrailing: CGFloat
    let observedReserve: CGFloat
    let syncReserveBox: OrbitStageSyncReserveBox?

    private var effectiveTrailingReserve: CGFloat {
        syncReserveBox?.trailingReserve ?? observedReserve
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let reserve = effectiveTrailingReserve
        let availableWidth = proposal.width.map { max(1, $0 - baseLeading - baseTrailing - reserve) }
        let childSize = child.sizeThatFits(ProposedViewSize(width: availableWidth, height: proposal.height))
        let totalWidth = proposal.width ?? (childSize.width + baseLeading + baseTrailing + reserve)
        return CGSize(width: totalWidth, height: childSize.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let child = subviews.first else { return }
        let reserve = effectiveTrailingReserve
        let laneWidth = max(1, bounds.width - baseLeading - baseTrailing - reserve)
        child.place(
            at: CGPoint(x: bounds.minX + baseLeading, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: laneWidth, height: bounds.height)
        )
    }
}

/// Isolates `controller.overviewReserveWidth` reads off `OrbitMacStageConversationView.body` so
/// docking/undocking or animating the Overview panel never re-evaluates `placeholderHeights`,
/// `turnTopGaps`, `stableSubagentIdentities`, or the mounted turn list.
private struct OrbitMacStageTrailingReservePadding: ViewModifier {
    @Bindable var controller: OrbitMacStageConversationController
    let baseLeading: CGFloat
    let baseTrailing: CGFloat
    let compactMode: Bool

    func body(content: Content) -> some View {
        let reserve = compactMode ? 0.0 : controller.overviewReserveWidth
        OrbitStageLaneReserveLayout(
            baseLeading: baseLeading,
            baseTrailing: baseTrailing,
            observedReserve: reserve,
            syncReserveBox: compactMode ? nil : controller.syncReserveBox
        ) {
            content
        }
    }
}

private struct OrbitMacStageWithOverviewReserve<Content: View>: View {
    @Bindable var controller: OrbitMacStageConversationController
    let compactMode: Bool
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View {
        content(compactMode ? 0.0 : controller.overviewReserveWidth)
    }
}
