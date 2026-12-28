import AppKit
import Observation
import os
import OrbitAppleDesign
import SwiftUI

// MARK: - Observable Stage Viewport Controller (Bridges AppKit Container & Native SwiftUI Stream)

/// Key-stable visible turn bounds immune to index shifts when older pages prepend at index 0.
/// Carries optional pixel- and velocity-expanded mount bounds (`mountedFirstKey` / `mountedLastKey`)
/// computed by `OrbitStageViewportWindowPlanner` so fast trackpad flicks keep multi-viewport
/// directional runway mounted without mid-flick teardown or white-screen flashes.
struct OrbitVisibleTurnWindow: Equatable {
    let firstKey: String
    let lastKey: String
    var mountedFirstKey: String? = nil
    var mountedLastKey: String? = nil
}

/// Synchronous reading-lane geometry mirror read inside `OrbitStageLaneReserveLayout`:
/// - At rest (`lockedLaneWidth == nil`): reserves `trailingReserve` for a docked Overview panel.
/// - During `.lockedGlide` split transitions (`lockedLaneWidth != nil`): freezes ONLY the inner
///   reading lane to `(lockedLaneWidth, lockedMinX)` while `conversationHostingView` & its
///   `NSScrollView` stay permanently pinned to 100% full Stage width — so the scroll area,
///   vertical scrollbar, hit-test region, and top Liquid Glass scroll-edge pocket NEVER shrink
///   or teleport inward while still delivering 0 intermediate TextKit / SwiftUI reflows at 120fps.
struct OrbitStageSyncLaneGeometry: Equatable, Sendable {
    var trailingReserve: CGFloat = 0
    var lockedLaneWidth: CGFloat? = nil
    var lockedMinX: CGFloat = 0
}

/// Non-observed synchronous mirror of Stage lane geometry read inside `OrbitStageLaneReserveLayout`
/// so simultaneous AppKit width/split updates and Overview reserve switches always observe the
/// exact matching `(hostWidth, laneGeometry)` pair in the same synchronous layout pass.
final class OrbitStageSyncReserveBox: Sendable {
    private let state = OSAllocatedUnfairLock<OrbitStageSyncLaneGeometry>(
        initialState: OrbitStageSyncLaneGeometry()
    )

    var geometry: OrbitStageSyncLaneGeometry {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    var trailingReserve: CGFloat {
        get { state.withLock { $0.trailingReserve } }
        set { state.withLock { $0.trailingReserve = newValue } }
    }

    func setLockedLane(width: CGFloat, minX: CGFloat) {
        let clampedW = width.isFinite ? max(1, width) : 1
        let clampedX = minX.isFinite ? max(0, minX) : 0
        state.withLock {
            $0.lockedLaneWidth = clampedW
            $0.lockedMinX = clampedX
        }
    }

    func clearLockedLane(trailingReserve: CGFloat? = nil) {
        state.withLock {
            $0.lockedLaneWidth = nil
            $0.lockedMinX = 0
            if let trailingReserve {
                $0.trailingReserve = trailingReserve.isFinite ? max(0, trailingReserve) : 0
            }
        }
    }
}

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
    var scrollToTurnKey: String?
    var scrollToTurnNonce: Int = 0
    var scrollToBottomNonce: Int = 0
    var isNearBottom: Bool = true
    var activeVisibleTurnKey: String?
    var visibleTurnWindow: OrbitVisibleTurnWindow?
    var highlightedTurnKey: String?
    var topSafeAreaInset: CGFloat = 0
    var bottomDockInset: CGFloat = 118
    /// Resting effective reading-column width (`<= stageMaxReadingWidth`) quantized to
    /// `OrbitStageTurnHeightCache.widthBucket` steps, updated ONLY when Stage settles at rest
    /// (never mid-drag or mid-animation) so narrow panes keep accurate turn-height caches and
    /// offscreen placeholder estimates without mixing `360pt` and `740pt` heights.
    var effectiveReadingColumnWidth: CGFloat? = nil
    /// Leaf-isolated revision observed ONLY by `OrbitMacStageTrailingReservePadding` to force a
    /// synchronous Tick-0 layout pass when locking/unlocking the inner reading lane at unchanged
    /// full-Stage host width (never bumped on intermediate 120Hz animation frames).
    var laneLayoutRevision: UInt64 = 0
    var overviewReserveWidth: CGFloat = 0 {
        didSet {
            syncReserveBox.trailingReserve = overviewReserveWidth
        }
    }
    @ObservationIgnored let syncReserveBox = OrbitStageSyncReserveBox()
    /// Non-observed hook invoked by `OrbitStageContainerViewController` immediately before a
    /// split-pane width transition changes the reading column width so `OrbitMacScrollViewObserver`
    /// preserves the user's exact visible turn anchor without triggering any SwiftUI invalidation.
    @ObservationIgnored var scrollObserverOnPrepareForWidthTransition: (() -> Void)?
    @ObservationIgnored var scrollObserverOnDidEndWidthTransition: (() -> Void)?
    @ObservationIgnored var onPrepareForWidthTransition: (() -> Void)?
    @ObservationIgnored var onDidEndWidthTransition: (() -> Void)?

    func notifyPrepareForWidthTransition() {
        scrollObserverOnPrepareForWidthTransition?()
        onPrepareForWidthTransition?()
    }

    func notifyDidEndWidthTransition() {
        scrollObserverOnDidEndWidthTransition?()
        onDidEndWidthTransition?()
    }
    /// Non-observed hook invoked immediately before idle progressive backfill mounts turns above
    /// a scrolled-up viewport so `OrbitMacScrollViewObserver` preserves exact visual anchor position.
    @ObservationIgnored var onPrepareForWindowMaterialize: (() -> Void)?

    func bumpLaneLayoutRevision() {
        laneLayoutRevision &+= 1
    }

    func updateRestingReadingColumnWidth(_ nextWidth: CGFloat) {
        guard nextWidth.isFinite, nextWidth > 1 else { return }
        let quantized = max(200, (nextWidth / 16.0).rounded() * 16.0)
        if let existing = effectiveReadingColumnWidth, abs(existing - quantized) < 1.0 {
            return
        }
        effectiveReadingColumnWidth = quantized
    }

    func setOverviewReserveWidth(_ nextReserve: CGFloat) {
        let clamped = nextReserve.isFinite ? max(0, nextReserve) : 0
        syncReserveBox.trailingReserve = clamped
        if abs(overviewReserveWidth - clamped) > 0.5 {
            overviewReserveWidth = clamped
        }
    }

    func updateTopSafeAreaInset(_ nextInset: CGFloat) {
        let clamped = nextInset.isFinite ? max(0, nextInset) : 0
        if abs(topSafeAreaInset - clamped) > 0.5 {
            topSafeAreaInset = clamped
        }
    }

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
final class OrbitStageRewindSheetState {
    var request: (hostId: String, agentId: String, seq: UInt64, promptText: String)?
}

// MARK: - Unified Floating-Dock Layout Metrics (Main Stage + Compact Floating Conversation Surfaces)

enum OrbitMacConversationDockMetrics {
    static func bottomSpacerHeight(
        compactMode: Bool,
        hasFloatingBottomDock: Bool,
        bottomDockInset: CGFloat,
        isLastTurnStreamingWithoutFooter: Bool
    ) -> CGFloat {
        let clampedInset = bottomDockInset.isFinite ? max(0, bottomDockInset) : 0
        if !compactMode {
            // Keep the last turn's footer slightly above the 28pt bottom scroll feather when resting
            // at bottom so resting turns stay 100% crisp while scrolling up glides seamlessly into the veil.
            let baseInset = max(112, clampedInset + 30)
            // Reserve +36pt (`14pt` inner gap + `22pt` footer bar) while the last turn is actively streaming
            // without a footer so when streaming ends and `OrbitMacTurnFooterView` mounts, net height delta is 0pt.
            let streamingFooterCushion: CGFloat = isLastTurnStreamingWithoutFooter ? 36 : 0
            return baseInset + streamingFooterCushion
        }
        if hasFloatingBottomDock {
            return max(76, clampedInset + 22)
        }
        return 24
    }

    static func jumpToLatestBottomInset(
        compactMode: Bool,
        hasFloatingBottomDock: Bool,
        bottomDockInset: CGFloat
    ) -> CGFloat {
        let clampedInset = bottomDockInset.isFinite ? max(0, bottomDockInset) : 0
        if !compactMode {
            return max(96, clampedInset + 12)
        }
        if hasFloatingBottomDock {
            return max(64, clampedInset + 10)
        }
        return 16
    }
}

// MARK: - Isolated Stage Subviews (Decouple Root Turn List from Volatile State)

struct OrbitMacStageBottomSpacer: View {
    @Bindable var controller: OrbitMacStageConversationController
    let compactMode: Bool
    var hasFloatingBottomDock: Bool = false
    let isLastTurnStreamingWithoutFooter: Bool

    var body: some View {
        let height = OrbitMacConversationDockMetrics.bottomSpacerHeight(
            compactMode: compactMode,
            hasFloatingBottomDock: hasFloatingBottomDock,
            bottomDockInset: controller.bottomDockInset,
            isLastTurnStreamingWithoutFooter: isLastTurnStreamingWithoutFooter
        )
        Color.clear
            .frame(height: height)
    }
}

struct OrbitMacStageForkedFromContainer: View {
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

/// Per-slot `@Observable` wrapper that defers reading `slot.turn` & `slot.turnVersion` until
/// inside this individual row's `body` (and skips reading `slot.turn` completely while offscreen
/// virtualized behind `collapsedHeight`), preventing 32ms tail streaming deltas from invalidating
/// `OrbitMacStageConversationView.body` or any of the `N - 1` historical turns.
struct OrbitMacStageTurnSlotRow: View {
    let slot: OrbitStageTurnSlot
    let scopeKey: String
    let widthBucket: Int
    let fontBucket: Int
    let topGap: CGFloat
    let collapsedHeight: CGFloat?
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry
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
    var isAwaitingStaleRefresh: Bool = false
    var lifecyclePhase: OrbitStageTurnLifecyclePhase = .settled
    let foregroundPhase: FfiForegroundTurnPhase?
    let liveSubagents: [OrbitOverviewSubagentItem]
    let subagentEntries: [FfiSessionSubagentEntry]

    var body: some View {
        if let measuredHeight = collapsedHeight {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: measuredHeight)
                .background(
                    OrbitMacTurnFrameReporter(
                        turnKey: slot.key,
                        anchorRegistry: anchorRegistry,
                        heightCacheContext: nil
                    )
                )
                .padding(.top, topGap)
        } else {
            let liveTurn = slot.turn
            let liveTurnVersion = slot.turnVersion
            OrbitMacStageUnifiedTurnRow(
                scopeKey: scopeKey,
                widthBucket: widthBucket,
                fontBucket: fontBucket,
                turn: liveTurn,
                turnVersion: liveTurnVersion,
                topGap: topGap,
                collapsedHeight: nil,
                anchorRegistry: anchorRegistry,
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
                isAwaitingStaleRefresh: isAwaitingStaleRefresh,
                lifecyclePhase: lifecyclePhase,
                foregroundPhase: foregroundPhase,
                liveSubagents: liveSubagents,
                subagentEntries: subagentEntries
            )
            .equatable()
        }
    }
}

/// Unified turn wrapper embedding `OrbitMacTurnFrameReporter` INSIDE the `.equatable()` boundary
/// so unchanged historical turns short-circuit the entire row + `GeometryReader` subtree in O(1)!
struct OrbitMacStageUnifiedTurnRow: View, Equatable {
    let scopeKey: String
    let widthBucket: Int
    let fontBucket: Int
    let turn: FfiStageTurn
    let turnVersion: UInt64
    let topGap: CGFloat
    let collapsedHeight: CGFloat?
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry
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
    var isAwaitingStaleRefresh: Bool = false
    var lifecyclePhase: OrbitStageTurnLifecyclePhase = .settled
    let foregroundPhase: FfiForegroundTurnPhase?
    let liveSubagents: [OrbitOverviewSubagentItem]
    let subagentEntries: [FfiSessionSubagentEntry]

    static func == (lhs: OrbitMacStageUnifiedTurnRow, rhs: OrbitMacStageUnifiedTurnRow) -> Bool {
        // Fast O(1) short-circuit for off-screen height placeholders BEFORE comparing subagent arrays
        // or turn metadata: a collapsed placeholder renders only `Color.clear` at `collapsedHeight` + `topGap`.
        if let lhsHeight = lhs.collapsedHeight, let rhsHeight = rhs.collapsedHeight {
            return lhsHeight == rhsHeight
                && lhs.topGap == rhs.topGap
                && lhs.scopeKey == rhs.scopeKey
                && lhs.turn.key == rhs.turn.key
        }
        guard lhs.collapsedHeight == nil && rhs.collapsedHeight == nil else {
            return false
        }
        guard lhs.router === rhs.router
            && lhs.anchorRegistry === rhs.anchorRegistry
            && lhs.scopeKey == rhs.scopeKey
            && lhs.widthBucket == rhs.widthBucket
            && lhs.fontBucket == rhs.fontBucket
            && lhs.topGap == rhs.topGap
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
            && lhs.isAwaitingStaleRefresh == rhs.isAwaitingStaleRefresh
            && lhs.lifecyclePhase == rhs.lifecyclePhase
            && lhs.foregroundPhase == rhs.foregroundPhase
            && lhs.liveSubagents == rhs.liveSubagents
            && OrbitMacStageTurnCardView.subagentEntriesEqual(
                lhs.subagentEntries,
                rhs.subagentEntries,
                requiresLiveStatus: !lhs.liveSubagents.isEmpty || !rhs.liveSubagents.isEmpty
            ) else {
            return false
        }
        if lhs.turnVersion > 0 && rhs.turnVersion > 0 {
            return lhs.turnVersion == rhs.turnVersion && lhs.turn.key == rhs.turn.key
        }
        return lhs.turn == rhs.turn
    }

    var body: some View {
        Group {
            if let measuredHeight = collapsedHeight {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: measuredHeight)
            } else {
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
                    isAwaitingStaleRefresh: isAwaitingStaleRefresh,
                    lifecyclePhase: lifecyclePhase,
                    foregroundPhase: foregroundPhase,
                    liveSubagents: liveSubagents,
                    subagentEntries: subagentEntries
                )
                .equatable()
            }
        }
        .background(
            OrbitMacTurnFrameReporter(
                turnKey: turn.key,
                anchorRegistry: anchorRegistry,
                heightCacheContext: collapsedHeight == nil
                    ? (scopeKey: scopeKey, turnVersion: turnVersion, widthBucket: widthBucket, fontBucket: fontBucket)
                    : nil
            )
        )
        .padding(.top, topGap)
    }
}

struct OrbitMacStageActivityWaveContainer: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let scope: OrbitSessionScopeKey
    @Bindable var stageStore: OrbitStageStore
    let isForegroundRunning: Bool
    let topPadding: CGFloat

    private var isOverviewVisible: Bool {
        store.workspacePanel == .conversation
            && store.activeScope != nil
            && (store.stageCanDockOverview ? preferences.isOverviewPanelOpen : store.isOverviewPopoverOpen)
    }

    var body: some View {
        if isForegroundRunning && store.fleet.totalPendingApprovals == 0 {
            EmptyView()
        } else {
            let insights = stageStore.insights
            let agentCard = stageStore.agentCard
            let hostDetail = store.fleet.hostDetailsById[scope.hostId]
            let armedTimers = OrbitMacStageOverviewLogic.armedTimers(for: scope.agentId, in: hostDetail)
            let activeGoal = OrbitMacStageOverviewLogic.activeGoal(for: scope.agentId, in: hostDetail)
            let rawBackgroundTasks = insights?.backgroundTasks ?? []
            let insightsSubagents = insights?.subagents ?? []
            let hasCandidateActivity = !armedTimers.isEmpty
                || activeGoal != nil
                || rawBackgroundTasks.contains(where: { $0.status == .running })
                || insightsSubagents.contains(where: { $0.status == .running })
                || agentCard?.hasRunningSubagents == true
                || agentCard?.hasBackgroundTasks == true
                || agentCard?.hasArmedTimers == true
                || agentCard?.hasPendingAsyncWork == true
                || agentCard?.isBackgroundWaiting == true
                || store.fleet.totalPendingApprovals > 0

            if !hasCandidateActivity {
                EmptyView()
            } else {
                let subagents = OrbitMacStageOverviewLogic.collectSubagents(
                    hostId: scope.hostId,
                    parentAgentId: scope.agentId,
                    hostDetailsById: store.fleet.hostDetailsById,
                    hostsById: store.fleet.hostsById,
                    insightsSubagents: insightsSubagents,
                    archivedProviderSubagentKeys: store.ui.archivedProviderSubagentKeys,
                    backgroundTasks: rawBackgroundTasks,
                    fleetSnapshotToken: store.fleet.snapshotToken
                )

                if let wave = OrbitMacStageOverviewLogic.resolveActivityWave(
                    isForegroundRunning: isForegroundRunning,
                    subagents: subagents,
                    backgroundTasks: rawBackgroundTasks,
                    armedTimers: armedTimers,
                    activeGoal: activeGoal
                ) {
                    let tapAction = OrbitMacStageOverviewLogic.resolveActivityWaveTapAction(
                        model: wave,
                        isOverviewVisible: isOverviewVisible
                    )
                    let tooltip: String? = {
                        switch tapAction {
                        case .none:
                            return nil
                        case let .openSubagent(item):
                            return OrbitL10n.fmt("Open %@", item.title)
                        case .openOverviewSection:
                            return OrbitL10n.tr("Open Overview")
                        }
                    }()
                    OrbitMacStageOverviewActivityWaveView(
                        model: wave,
                        isInteractive: tapAction != .none,
                        tooltip: tooltip
                    ) {
                        performTapAction(tapAction)
                    }
                    .padding(.top, topPadding)
                }
            }
        }
    }

    private func performTapAction(_ action: OrbitActivityWaveTapAction) {
        switch action {
        case .none:
            return
        case let .openSubagent(item):
            if let childId = item.childAgentId, !childId.isEmpty {
                let targetId = (!item.hostId.isEmpty && item.hostId != scope.hostId)
                    ? "\(item.hostId)::\(childId)"
                    : childId
                store.openInspectorTab(
                    .subagent,
                    title: item.title,
                    targetId: targetId,
                    parentAgentId: item.parentAgentId ?? scope.agentId,
                    explicitHostId: item.hostId.isEmpty ? nil : item.hostId
                )
            } else if let pid = item.providerSubagentId, !pid.isEmpty {
                let targetId = (!item.hostId.isEmpty && item.hostId != scope.hostId)
                    ? "\(item.hostId)::\(pid)"
                    : pid
                store.openInspectorTab(
                    .subagent,
                    title: item.title,
                    targetId: targetId,
                    providerSubagentId: pid,
                    parentAgentId: item.parentAgentId ?? scope.agentId,
                    explicitHostId: item.hostId.isEmpty ? nil : item.hostId
                )
            } else {
                store.ui.openOverviewSectionRequest = .subagents
                store.toggleOverviewPanel(preferences: preferences, openOverride: true)
            }
        case let .openOverviewSection(section):
            store.ui.openOverviewSectionRequest = section
            store.toggleOverviewPanel(preferences: preferences, openOverride: true)
        }
    }
}
