import Combine
import Foundation
import SwiftUI
import UIKit

/// Outcome of applying an incremental `FfiAgentStagePrependDelta` to `OrbitStageStreamState`.
public enum OrbitStagePrependApplyResult: Equatable, Sendable {
    case fallbackRequired
    case ignored
    case applied(
        prependedTurns: Int,
        headKeyChanged: Bool,
        oldestSeqAdvanced: Bool,
        hasOlderHistory: Bool
    )
}

/// Outcome of an older-history pagination attempt (`loadOlderStagePrependParity`).
public enum OrbitOlderStageLoadResult: Equatable, Sendable {
    case prepended(turnsAdded: Int, headKeyChanged: Bool, oldestSeqAdvanced: Bool, hasOlderHistory: Bool)
    case fallbackDispatched
    case noProgress(hasOlderHistory: Bool)
    case noMoreHistory
    case skipped

    public var didPrepend: Bool {
        if case let .prepended(turnsAdded, headKeyChanged, oldestSeqAdvanced, _) = self {
            return turnsAdded > 0 || headKeyChanged || oldestSeqAdvanced
        }
        return false
    }

    public var addedTurnCount: Int {
        if case let .prepended(turnsAdded, _, _, _) = self {
            return turnsAdded
        }
        return 0
    }

    /// True when the fetched page advanced `oldestLoadedSeq` by merging completely into
    /// Turn 0 without prepending any new visible turn head, so the caller should auto-continue.
    public var mergedIntoFirstTurnOnly: Bool {
        if case let .prepended(turnsAdded, headKeyChanged, oldestSeqAdvanced, _) = self {
            return turnsAdded == 0 && !headKeyChanged && oldestSeqAdvanced
        }
        return false
    }

    public var hasOlderHistory: Bool {
        switch self {
        case let .prepended(_, _, _, hasOlder): return hasOlder
        case let .noProgress(hasOlder): return hasOlder
        case .fallbackDispatched: return true
        case .noMoreHistory, .skipped: return false
        }
    }
}

/// Isolated high-frequency observable slice for the active conversation transcript & decision dock.
/// Separating this from `OrbitIosStore` prevents 20–40 Hz token deltas from triggering `objectWillChange`
/// across Sidebar, Settings, Composer, Search, and Shell containers.
@MainActor
public final class OrbitStageStreamState: ObservableObject {
    public nonisolated let objectWillChange = ObservableObjectPublisher()

    @OrbitBatchedPublished(skipDuplicateCheck: true, onDidSet: { state, _, _ in
        if !state.isRestoringCachedSnapshot {
            state.rebuildCachedFlattenedRows()
        }
        state.syncCoarseSubProjectionVersions()
    })
    public internal(set) var agentStage: FfiAgentStage? = nil

    @OrbitBatchedPublished public internal(set) var agentStageHostId: String? = nil
    @OrbitBatchedPublished public internal(set) var stageHasOlderTurns: Bool = false
    @OrbitBatchedPublished public internal(set) var hasOlderHistory: Bool = false
    @OrbitBatchedPublished public internal(set) var windowStartTurnIndex: UInt32 = 0
    @OrbitBatchedPublished public internal(set) var oldestLoadedSeq: UInt64 = 0
    @OrbitBatchedPublished public internal(set) var totalTurnCount: UInt32 = 0
    @OrbitBatchedPublished public internal(set) var auxRevision: UInt64 = 0
    @OrbitBatchedPublished public internal(set) var activeTurnKey: String? = nil

    @OrbitBatchedPublished(onDidSet: { state, oldValue, newValue in
        if oldValue != newValue {
            state.syncCoarseSubProjectionVersions()
        }
    })
    public internal(set) var pendingPlanApproval: FfiPendingPlanApproval? = nil

    @OrbitBatchedPublished public internal(set) var isLoadingOlderTurns: Bool = false
    @OrbitBatchedPublished public internal(set) var isStageHydrating: Bool = false
    @OrbitBatchedPublished public internal(set) var activeStageLoadError: String? = nil
    /// Monotonic counter incremented whenever older-history turns are prepended so `StreamStageView`
    /// can compensate scroll offsets cleanly without mistaking tail streaming updates for prepends.
    @OrbitBatchedPublished public internal(set) var prependCommitVersion: UInt64 = 0
    @OrbitBatchedPublished public internal(set) var lastPrependAddedTurnCount: Int = 0
    /// Monotonic counter incremented when the user submits a prompt so Stage scrolls to bottom cleanly.
    @OrbitBatchedPublished public internal(set) var userPromptSubmittedVersion: UInt64 = 0

    // Coarse-grained published tokens bumped ONLY when each specific sub-projection changes
    // (never on assistant prose token deltas), enabling Wave B4/B5 views to avoid 30Hz invalidations.
    @OrbitBatchedPublished public internal(set) var decisionDockVersion: UInt64 = 0
    @OrbitBatchedPublished public internal(set) var planShelfVersion: UInt64 = 0
    @OrbitBatchedPublished public internal(set) var activityWaveVersion: UInt64 = 0
    @OrbitBatchedPublished public internal(set) var overviewSummaryVersion: UInt64 = 0

    struct DecisionDockSnapshot: Equatable {
        let hostId: String?
        let agentId: String?
        let pendingPermissions: [FfiTimelineItem]
        let pendingQuestions: [FfiTimelineItem]
        let pendingPlanApproval: FfiPendingPlanApproval?
        let isAwaitingPermission: Bool
    }

    struct PlanShelfSnapshot: Equatable {
        let hostId: String?
        let agentId: String?
        let planSteps: [SessionPlanStepView]
        let latestTurnAnchorSeq: UInt64?
        let isForegroundRunning: Bool
        let isAwaitingPermission: Bool
    }

    struct ActivityWaveSnapshot: Equatable {
        let hostId: String?
        let agentId: String?
        let isForegroundRunning: Bool
        let isBackgroundWaiting: Bool
        let activityState: FfiAgentActivityState?
        let foregroundPhase: FfiForegroundTurnPhase?
        let statusLabel: String?
        let hasRunningSubagents: Bool
        let hasPendingAsyncWork: Bool
        let waitingOn: FfiAgentWaitingSummary?
        let subagents: [FfiSessionSubagentEntry]
        let backgroundTasks: [FfiSessionBackgroundTask]
        let latestTurnHasActiveItem: Bool
        let latestTurnLiveLabel: String?
        let latestTurnLiveDetail: String?
    }

    struct OverviewSummarySnapshot: Equatable {
        let hostId: String?
        let agentId: String?
        let touchedFiles: [FfiSessionTouchedFile]
        let backgroundTasks: [FfiSessionBackgroundTask]
        let subagents: [FfiSessionSubagentEntry]
        let detectedLocalUrls: [String]
        let planSteps: [SessionPlanStepView]
        let sessionTurnDiffsCount: Int
        let pendingPermissionsCount: Int
        let pendingQuestionsCount: Int
        let hasPendingPlanApproval: Bool
        let statusLabel: String?
        let isForegroundRunning: Bool
    }

    var lastDecisionDockSnapshot: DecisionDockSnapshot?
    var lastPlanShelfSnapshot: PlanShelfSnapshot?
    var lastActivityWaveSnapshot: ActivityWaveSnapshot?
    var lastOverviewSummarySnapshot: OverviewSummarySnapshot?

    private var isBatchingObjectWillChange = false
    private var didEmitWillChangeInBatch = false
    private var deferredBatchSubjectEmits: [() -> Void] = []

    func emitWillChangeIfNeeded() {
        if isBatchingObjectWillChange {
            if !didEmitWillChangeInBatch {
                didEmitWillChangeInBatch = true
                objectWillChange.send()
            }
        } else {
            objectWillChange.send()
        }
    }

    func enqueueOrEmitBatchSubject(_ emit: @escaping () -> Void) {
        if isBatchingObjectWillChange {
            deferredBatchSubjectEmits.append(emit)
        } else {
            emit()
        }
    }

    /// Coalesces multiple sequential state mutations into at most one `objectWillChange.send()`,
    /// and flushes Combine `$property` notifications once the batch completes.
    func performBatchedMutation(_ body: () -> Void) {
        if isBatchingObjectWillChange {
            body()
            return
        }
        isBatchingObjectWillChange = true
        didEmitWillChangeInBatch = false
        body()
        isBatchingObjectWillChange = false
        didEmitWillChangeInBatch = false
        if !deferredBatchSubjectEmits.isEmpty {
            let emits = deferredBatchSubjectEmits
            deferredBatchSubjectEmits.removeAll(keepingCapacity: true)
            for emit in emits {
                emit()
            }
        }
    }

    private var olderTurnsLoadGeneration: UInt64 = 0
    var isRestoringCachedSnapshot = false
    private var memoryWarningObserver: NSObjectProtocol?

    private struct CachedSessionSnapshot {
        let scopeKey: String
        let hostId: String
        let stage: FfiAgentStage
        let flattenedRows: [StageDisplayRow]
        let rowIndexById: [String: Int]
        let flattenedOptions: ProjectionOptions?
        let auxRevision: UInt64
        let windowStartTurnIndex: UInt32
        let oldestLoadedSeq: UInt64
        let totalTurnCount: UInt32
        let activeTurnKey: String?
        let pendingPlanApproval: FfiPendingPlanApproval?
        let stageHasOlderTurns: Bool
        let hasOlderHistory: Bool
        let stageTurnLimit: UInt32
    }

    private static let maxCachedSessionSnapshots = 6
    private var cachedSessionOrder: [String] = []
    private var cachedSessionsByScope: [String: CachedSessionSnapshot] = [:]

    // StageDisplayRow is module-internal; the Stage view consumes this cache directly.
    var cachedFlattenedRows: [StageDisplayRow] = []
    public internal(set) var cachedRowIndexById: [String: Int] = [:]
    /// Monotonic revision incremented strictly when `cachedFlattenedRows` changes,
    /// enabling O(1) `StageFlattenedRowsList.==` during 20–40 Hz streaming updates.
    public internal(set) var rowsVersion: UInt64 = 0
    var cachedTurnSlices: [[StageDisplayRow]] = []
    var cachedFirstStepBearingTurnKey: String? = nil
    var pendingIncrementalReplaceFromTurnIndex: Int? = nil
    var pendingPrependTailChangedTurnKeys: Set<String> = []

    struct ProjectionOptions: Equatable {
        var isLatestTurnActive = false
        var activeTurnKey: String? = nil
        var agentStatusLabel: String?
        var hasLiveBackgroundTasks = false
        var stepDisplayMode: OrbitStepDisplayMode = .defaultMode
        var isPersonalAgentSession = false
        var languageCode: String = OrbitL10n.resolvedLanguageCode

        func matchesGlobalFields(of other: ProjectionOptions) -> Bool {
            activeTurnKey == other.activeTurnKey
                && stepDisplayMode == other.stepDisplayMode
                && isPersonalAgentSession == other.isPersonalAgentSession
                && languageCode == other.languageCode
        }
    }
    var projectionOptions = ProjectionOptions()
    var lastFlattenedTurns: [FfiStageTurn] = []
    var lastFlattenedOptions: ProjectionOptions? = nil

    public init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearSessionCache()
            }
        }
    }

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Saves the current populated session stage and pre-flattened rows into an in-memory LRU cache
    /// so switching back between recent conversations renders immediately without full re-flattening.
    func cacheCurrentSession(scopeKey: String, stageTurnLimit: UInt32) {
        guard !scopeKey.isEmpty,
              let stage = agentStage,
              let hostId = agentStageHostId,
              !stage.turns.isEmpty else {
            return
        }
        let snapshot = CachedSessionSnapshot(
            scopeKey: scopeKey,
            hostId: hostId,
            stage: stage,
            flattenedRows: cachedFlattenedRows,
            rowIndexById: cachedRowIndexById,
            flattenedOptions: lastFlattenedOptions,
            auxRevision: auxRevision,
            windowStartTurnIndex: windowStartTurnIndex,
            oldestLoadedSeq: oldestLoadedSeq,
            totalTurnCount: totalTurnCount,
            activeTurnKey: activeTurnKey,
            pendingPlanApproval: pendingPlanApproval,
            stageHasOlderTurns: stageHasOlderTurns,
            hasOlderHistory: hasOlderHistory,
            stageTurnLimit: stageTurnLimit
        )
        cachedSessionsByScope[scopeKey] = snapshot
        cachedSessionOrder.removeAll { $0 == scopeKey }
        cachedSessionOrder.append(scopeKey)
        while cachedSessionOrder.count > Self.maxCachedSessionSnapshots {
            let evicted = cachedSessionOrder.removeFirst()
            cachedSessionsByScope.removeValue(forKey: evicted)
        }
    }

    /// Restores a cached session snapshot atomically without running `OrbitStageRowBuilder.flatten`.
    /// Returns the cached `stageTurnLimit` on hit so incremental delta refresh preserves window size.
    func restoreCachedSession(scopeKey: String) -> UInt32? {
        guard let snap = cachedSessionsByScope[scopeKey] else { return nil }
        cachedSessionOrder.removeAll { $0 == scopeKey }
        cachedSessionOrder.append(scopeKey)

        lastFlattenedTurns = snap.stage.turns
        if let opts = snap.flattenedOptions, opts.languageCode == OrbitL10n.resolvedLanguageCode {
            projectionOptions = opts
            lastFlattenedOptions = opts
        } else {
            lastFlattenedOptions = nil
        }
        cachedTurnSlices = []
        cachedFirstStepBearingTurnKey = nil
        pendingIncrementalReplaceFromTurnIndex = nil
        pendingPrependTailChangedTurnKeys = []
        cachedFlattenedRows = snap.flattenedRows
        cachedRowIndexById = snap.rowIndexById
        rowsVersion &+= 1

        performBatchedMutation {
            isRestoringCachedSnapshot = true
            agentStage = snap.stage
            isRestoringCachedSnapshot = false

            if agentStageHostId != snap.hostId { agentStageHostId = snap.hostId }
            if auxRevision != snap.auxRevision { auxRevision = snap.auxRevision }
            if windowStartTurnIndex != snap.windowStartTurnIndex { windowStartTurnIndex = snap.windowStartTurnIndex }
            if oldestLoadedSeq != snap.oldestLoadedSeq { oldestLoadedSeq = snap.oldestLoadedSeq }
            if totalTurnCount != snap.totalTurnCount { totalTurnCount = snap.totalTurnCount }
            if activeTurnKey != snap.activeTurnKey { activeTurnKey = snap.activeTurnKey }
            if pendingPlanApproval != snap.pendingPlanApproval { pendingPlanApproval = snap.pendingPlanApproval }
            setStageHasOlderTurns(snap.stageHasOlderTurns)
            setHasOlderHistory(snap.hasOlderHistory)
        }
        return snap.stageTurnLimit
    }

    func evictCachedSession(scopeKey: String) {
        cachedSessionsByScope.removeValue(forKey: scopeKey)
        cachedSessionOrder.removeAll { $0 == scopeKey }
    }

    func evictCachedSessions(hostId: String) {
        cachedSessionsByScope = cachedSessionsByScope.filter { $0.value.hostId != hostId }
        cachedSessionOrder.removeAll { cachedSessionsByScope[$0] == nil }
    }

    func clearSessionCache() {
        cachedSessionsByScope.removeAll()
        cachedSessionOrder.removeAll()
    }

    internal func setIncrementalReplaceHint(fromTurnIndex: Int?) {
        pendingIncrementalReplaceFromTurnIndex = fromTurnIndex
    }

    private var olderHistoryWake: (token: UUID, hostId: String, agentId: String, signal: AsyncStream<Void>.Continuation)?

    func olderHistoryNotifications(hostId: String, agentId: String) -> (stream: AsyncStream<Void>, token: UUID) {
        finishOlderHistoryWait()
        let token = UUID()
        let (stream, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        olderHistoryWake = (token, hostId, agentId, signal)
        return (stream, token)
    }

    func signalOlderHistory(hostId: String, agentId: String) {
        guard let wake = olderHistoryWake, wake.hostId == hostId, wake.agentId == agentId else { return }
        wake.signal.yield(())
    }

    func cancelOlderHistoryWait(token: UUID) {
        guard olderHistoryWake?.token == token else { return }
        finishOlderHistoryWait()
    }

    private func finishOlderHistoryWait() {
        olderHistoryWake?.signal.finish()
        olderHistoryWake = nil
    }

    /// Earliest loaded timeline sequence across the currently materialized turns.
    public var effectiveOldestLoadedSeq: UInt64 {
        if oldestLoadedSeq > 0 {
            return oldestLoadedSeq
        }
        guard let firstTurn = agentStage?.turns.first else { return 0 }
        return Self.earliestSeq(in: firstTurn)
    }

    /// True when the full-session outline proves earlier prompts exist before the earliest loaded seq
    /// (`outline_proves_older` parity with HarmonyOS & `orbit-client-core`).
    public var outlineProvesOlder: Bool {
        guard let stage = agentStage else { return false }
        let prompts = stage.insights.outlinePrompts
        guard !prompts.isEmpty else { return false }
        let oldest = effectiveOldestLoadedSeq
        guard oldest > 1 else { return false }
        if prompts.contains(where: { $0.seq > 0 && $0.seq < oldest }) {
            return true
        }
        return prompts.count > stage.turns.count
    }

    /// Unified flag indicating whether earlier history exists locally or remotely.
    public var effectiveHasOlderHistory: Bool {
        hasOlderHistory || stageHasOlderTurns || windowStartTurnIndex > 0 || outlineProvesOlder
    }

    @discardableResult
    func setAgentStage(_ next: FfiAgentStage?, force: Bool = false) -> Bool {
        switch (agentStage, next) {
        case (nil, nil):
            return false
        case let (lhs?, rhs?):
            let sameSession = lhs.hostId == rhs.hostId
                && lhs.agent?.agentId == rhs.agent?.agentId
            let unchanged = !force && sameSession
                && lhs.revision == rhs.revision
                && lhs.agent?.statusLabel == rhs.agent?.statusLabel
                && lhs.agent?.activityState == rhs.agent?.activityState
                && lhs.agent?.foregroundPhase == rhs.agent?.foregroundPhase
                && lhs.agent?.isRunning == rhs.agent?.isRunning
                && lhs.agent?.isForegroundRunning == rhs.agent?.isForegroundRunning
                && lhs.agent?.isBackgroundWaiting == rhs.agent?.isBackgroundWaiting
                && lhs.agent?.hasPendingAsyncWork == rhs.agent?.hasPendingAsyncWork
                && lhs.agent?.hasRunningSubagents == rhs.agent?.hasRunningSubagents
                && lhs.agent?.waitingOn == rhs.agent?.waitingOn
                && lhs.agent?.isAwaitingPermission == rhs.agent?.isAwaitingPermission
                && lhs.turns.count == rhs.turns.count
                && lhs.turns.first?.key == rhs.turns.first?.key
                && lhs.turns.last?.key == rhs.turns.last?.key
                && lhs.latestSeq == rhs.latestSeq
                && lhs.pendingPermissions.count == rhs.pendingPermissions.count
                && lhs.pendingQuestions.count == rhs.pendingQuestions.count
                && lhs.pendingPlanApproval == rhs.pendingPlanApproval
                && lhs.sessionTurnDiffs.count == rhs.sessionTurnDiffs.count
                && lhs.insights.backgroundTasks == rhs.insights.backgroundTasks
                && lhs.insights.subagents == rhs.insights.subagents
                && lhs.insights.planSteps == rhs.insights.planSteps
            if unchanged {
                return false
            }
            performBatchedMutation {
                if !sameSession {
                    resetPaginationMetadata()
                }
                agentStage = rhs
                syncDerivedPaginationMetadata(from: rhs)
            }
            return true
        case (_, nil):
            performBatchedMutation {
                agentStage = nil
                resetPaginationMetadata()
            }
            return true
        case (nil, let rhs?):
            performBatchedMutation {
                resetPaginationMetadata()
                agentStage = rhs
                syncDerivedPaginationMetadata(from: rhs)
            }
            return true
        }
    }

    func setAgentStageHostId(_ next: String?) {
        if agentStageHostId != next {
            agentStageHostId = next
        }
    }

    func setStageHasOlderTurns(_ next: Bool) {
        performBatchedMutation {
            if stageHasOlderTurns != next {
                stageHasOlderTurns = next
            }
            if next && !hasOlderHistory {
                hasOlderHistory = true
            } else if !next && windowStartTurnIndex == 0 && !outlineProvesOlder && hasOlderHistory {
                hasOlderHistory = false
            }
        }
    }

    func setHasOlderHistory(_ next: Bool) {
        if hasOlderHistory != next {
            hasOlderHistory = next
        }
    }

    private var fallbackOlderLoadGeneration: UInt64?

    func cancelOlderTurnsLoading() {
        olderTurnsLoadGeneration &+= 1
        fallbackOlderLoadGeneration = nil
        finishOlderHistoryWait()
        if isLoadingOlderTurns { isLoadingOlderTurns = false }
    }

    func beginLoadingOlderTurns() -> UInt64 {
        olderTurnsLoadGeneration &+= 1
        fallbackOlderLoadGeneration = nil
        if !isLoadingOlderTurns {
            isLoadingOlderTurns = true
        }
        return olderTurnsLoadGeneration
    }

    func handOffOlderTurnsLoadingToFallback(generation: UInt64) {
        guard olderTurnsLoadGeneration == generation else { return }
        fallbackOlderLoadGeneration = generation
        if !isLoadingOlderTurns {
            isLoadingOlderTurns = true
        }
    }

    func completeFallbackOlderTurnsLoading() {
        guard let gen = fallbackOlderLoadGeneration else { return }
        fallbackOlderLoadGeneration = nil
        endLoadingOlderTurns(generation: gen)
    }

    func isOlderTurnsLoadingHandedOffToFallback(generation: UInt64) -> Bool {
        fallbackOlderLoadGeneration == generation
    }

    func endLoadingOlderTurns(generation: UInt64) {
        guard olderTurnsLoadGeneration == generation else { return }
        if fallbackOlderLoadGeneration == generation {
            fallbackOlderLoadGeneration = nil
        }
        finishOlderHistoryWait()
        if isLoadingOlderTurns {
            isLoadingOlderTurns = false
        }
    }

    func setIsStageHydrating(_ next: Bool) {
        if isStageHydrating != next {
            isStageHydrating = next
        }
    }

    func setActiveStageLoadError(_ next: String?) {
        if activeStageLoadError != next {
            activeStageLoadError = next
        }
    }

    /// Applies an incremental `FfiAgentStagePrependDelta` cleanly in a single coalesced notification:
    /// head replacement + tail delta merge + strict aux guard (`omitSessionDiffs`-safe) + `hasOlderHistory` tracking.
    public func applyPrependDelta(
        _ delta: FfiAgentStagePrependDelta,
        hostId: String
    ) -> OrbitStagePrependApplyResult {
        if delta.fallbackFull {
            return .fallbackRequired
        }
        guard let current = agentStage else {
            return .fallbackRequired
        }
        guard current.hostId == hostId, delta.hostId == hostId,
              delta.agent.map({ $0.agentId == current.agent?.agentId }) ?? true,
              delta.revision >= current.revision else {
            return .ignored
        }

        let prevFirstKey = current.turns.first?.key ?? ""
        let prevTurnCount = current.turns.count
        let prevOldestSeq = effectiveOldestLoadedSeq

        var mergedTurns = current.turns
        let replaceHeadCount = Int(delta.replaceHeadCount)
        guard replaceHeadCount <= mergedTurns.count else { return .fallbackRequired }
        if replaceHeadCount > 0 || !delta.prependedTurns.isEmpty {
            mergedTurns.replaceSubrange(0..<replaceHeadCount, with: delta.prependedTurns)
        }

        let tailChangedKeys: Set<String>
        if !delta.tailChangedTurns.isEmpty {
            let tailFrom = Int(delta.tailReplaceFromTurnIndex)
            guard tailFrom <= mergedTurns.count else { return .fallbackRequired }
            mergedTurns.replaceSubrange(tailFrom..<mergedTurns.count, with: delta.tailChangedTurns)
            tailChangedKeys = Set(delta.tailChangedTurns.map(\.key))
        } else {
            tailChangedKeys = []
        }

        // Strict aux guard: only replace auxiliary payloads when aux actually changed, and never
        // wipe `sessionTurnDiffs` when `omitSessionDiffs: true` returned an empty array.
        let mustApplyAux = !delta.auxUnchanged || delta.auxRevision != auxRevision
        let nextPermissions = mustApplyAux ? delta.pendingPermissions : current.pendingPermissions
        let nextQuestions = mustApplyAux ? delta.pendingQuestions : current.pendingQuestions
        let nextDiffs: [FfiDiffFile] = {
            if !mustApplyAux { return current.sessionTurnDiffs }
            return delta.sessionTurnDiffs.isEmpty ? current.sessionTurnDiffs : delta.sessionTurnDiffs
        }()
        let nextInsights = mustApplyAux ? delta.insights : current.insights
        let nextPlanApproval = mustApplyAux ? delta.pendingPlanApproval : current.pendingPlanApproval

        let nextStage = FfiAgentStage(
            revision: delta.revision,
            hostId: delta.hostId,
            agent: delta.agent ?? current.agent,
            turns: mergedTurns,
            pendingPermissions: nextPermissions,
            pendingQuestions: nextQuestions,
            sessionTurnDiffs: nextDiffs,
            insights: nextInsights,
            latestSeq: max(delta.latestSeq, current.latestSeq),
            pendingPlanApproval: nextPlanApproval
        )

        var nextOldestSeq = oldestLoadedSeq
        if delta.oldestLoadedSeq > 0 {
            nextOldestSeq = delta.oldestLoadedSeq
        } else if let first = mergedTurns.first {
            let derived = Self.earliestSeq(in: first)
            if derived > 0 { nextOldestSeq = derived }
        }

        let nextFirstKey = mergedTurns.first?.key ?? ""
        let headKeyChanged = !nextFirstKey.isEmpty && nextFirstKey != prevFirstKey
        let netAddedTurns = max(0, mergedTurns.count - prevTurnCount)
        let oldestSeqAdvanced = prevOldestSeq > 0 && nextOldestSeq > 0 && nextOldestSeq < prevOldestSeq
        var effectiveOlder = false

        performBatchedMutation {
            if mustApplyAux {
                if auxRevision != delta.auxRevision {
                    auxRevision = delta.auxRevision
                }
                if pendingPlanApproval != delta.pendingPlanApproval {
                    pendingPlanApproval = delta.pendingPlanApproval
                }
            }
            if windowStartTurnIndex != delta.windowStartTurnIndex {
                windowStartTurnIndex = delta.windowStartTurnIndex
            }
            if oldestLoadedSeq != nextOldestSeq {
                oldestLoadedSeq = nextOldestSeq
            }
            if totalTurnCount != delta.totalTurnCount {
                totalTurnCount = delta.totalTurnCount
            }
            if activeTurnKey != delta.activeTurnKey {
                activeTurnKey = delta.activeTurnKey
            }

            pendingPrependTailChangedTurnKeys = tailChangedKeys
            agentStage = nextStage
            pendingPrependTailChangedTurnKeys = []

            effectiveOlder = delta.hasOlderHistory || delta.hasOlderTurns || delta.windowStartTurnIndex > 0 || outlineProvesOlder
            if hasOlderHistory != effectiveOlder {
                hasOlderHistory = effectiveOlder
            }
            let nextStageHasOlder = delta.hasOlderTurns || delta.hasOlderHistory
            if stageHasOlderTurns != nextStageHasOlder {
                stageHasOlderTurns = nextStageHasOlder
            }

            if netAddedTurns > 0 || headKeyChanged || !delta.prependedTurns.isEmpty || oldestSeqAdvanced {
                if lastPrependAddedTurnCount != netAddedTurns {
                    lastPrependAddedTurnCount = netAddedTurns
                }
                prependCommitVersion &+= 1
            }
        }

        return .applied(
            prependedTurns: netAddedTurns,
            headKeyChanged: headKeyChanged,
            oldestSeqAdvanced: oldestSeqAdvanced,
            hasOlderHistory: effectiveOlder
        )
    }

    /// Prepends a local cached slice of turns returned by `agentStageTurnsSlice`.
    public func applyPrependedTurnSlice(
        _ slice: [FfiStageTurn],
        newWindowStart: UInt32,
        hostId: String
    ) -> Int {
        guard let current = agentStage, current.hostId == hostId,
              newWindowStart < windowStartTurnIndex,
              slice.count == Int(windowStartTurnIndex - newWindowStart) else {
            return 0
        }
        let existingKeys = Set(current.turns.map(\.key))
        let uniquePrefix = slice.filter { !existingKeys.contains($0.key) }
        guard uniquePrefix.count == slice.count, Set(slice.map(\.key)).count == slice.count,
              slice.enumerated().allSatisfy({ $0.element.turnIndex == newWindowStart + UInt32($0.offset) }) else {
            return 0
        }

        var mergedTurns = uniquePrefix
        mergedTurns.append(contentsOf: current.turns)

        performBatchedMutation {
            if !uniquePrefix.isEmpty {
                let nextStage = FfiAgentStage(
                    revision: current.revision,
                    hostId: current.hostId,
                    agent: current.agent,
                    turns: mergedTurns,
                    pendingPermissions: current.pendingPermissions,
                    pendingQuestions: current.pendingQuestions,
                    sessionTurnDiffs: current.sessionTurnDiffs,
                    insights: current.insights,
                    latestSeq: current.latestSeq,
                    pendingPlanApproval: current.pendingPlanApproval
                )
                agentStage = nextStage
            }

            if windowStartTurnIndex != newWindowStart {
                windowStartTurnIndex = newWindowStart
            }
            if let first = mergedTurns.first {
                let derived = Self.earliestSeq(in: first)
                if derived > 0 && (oldestLoadedSeq == 0 || derived < oldestLoadedSeq) {
                    oldestLoadedSeq = derived
                }
            }
            let effectiveOlder = newWindowStart > 0 || hasOlderHistory || outlineProvesOlder
            let nextStageHasOlder = newWindowStart > 0 || hasOlderHistory
            if stageHasOlderTurns != nextStageHasOlder {
                stageHasOlderTurns = nextStageHasOlder
            }
            if hasOlderHistory != effectiveOlder {
                hasOlderHistory = effectiveOlder
            }

            if !uniquePrefix.isEmpty {
                if lastPrependAddedTurnCount != uniquePrefix.count {
                    lastPrependAddedTurnCount = uniquePrefix.count
                }
                prependCommitVersion &+= 1
            }
        }
        return uniquePrefix.count
    }

    private func resetPaginationMetadata() {
        olderTurnsLoadGeneration &+= 1
        finishOlderHistoryWait()
        if isLoadingOlderTurns { isLoadingOlderTurns = false }
        if stageHasOlderTurns { stageHasOlderTurns = false }
        if windowStartTurnIndex != 0 { windowStartTurnIndex = 0 }
        if oldestLoadedSeq != 0 { oldestLoadedSeq = 0 }
        if totalTurnCount != 0 { totalTurnCount = 0 }
        if auxRevision != 0 { auxRevision = 0 }
        if activeTurnKey != nil { activeTurnKey = nil }
        if pendingPlanApproval != nil { pendingPlanApproval = nil }
        if hasOlderHistory { hasOlderHistory = false }
        if lastPrependAddedTurnCount != 0 { lastPrependAddedTurnCount = 0 }
    }

    private func syncDerivedPaginationMetadata(from stage: FfiAgentStage) {
        if let first = stage.turns.first {
            let derived = Self.earliestSeq(in: first)
            if derived > 0 && (oldestLoadedSeq == 0 || derived < oldestLoadedSeq) {
                oldestLoadedSeq = derived
            }
        }
        if totalTurnCount < UInt32(stage.turns.count) {
            totalTurnCount = UInt32(stage.turns.count)
        }
        if outlineProvesOlder && !hasOlderHistory {
            hasOlderHistory = true
        }
    }

    static func earliestSeq(in turn: FfiStageTurn) -> UInt64 {
        var best: UInt64 = turn.anchorSeq > 0 ? turn.anchorSeq : UInt64.max
        func record(_ seq: UInt64) {
            if seq > 0 && seq < best { best = seq }
        }
        func recordItem(_ item: FfiTimelineItem?) {
            guard let item else { return }
            switch item {
            case let .userPrompt(seq, _, _, _, _, _, _, _, _),
                 let .assistantThinking(seq, _, _, _, _),
                 let .assistantMessage(seq, _, _, _, _, _),
                 let .toolCall(seq, _, _, _, _, _, _, _, _),
                 let .permissionRequest(seq, _, _, _, _, _, _, _, _, _, _),
                 let .questionRequest(seq, _, _, _, _),
                 let .notice(seq, _, _, _, _),
                 let .agentMessage(seq, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
                record(seq)
            }
        }
        recordItem(turn.userPrompt)
        recordItem(turn.agentMessage)
        recordItem(turn.foldedSteps.first)
        recordItem(turn.terminalReply)
        recordItem(turn.notices.first)
        if let firstComp = turn.compactions.first { record(firstComp.seq) }
        for seg in (turn.displaySegments ?? turn.liveSegments) {
            switch seg {
            case let .stepGroup(_, firstSeq, items, _, _, _, _, _, _, _, _, _):
                record(firstSeq)
                recordItem(items.first)
            case let .assistantMessage(_, item),
                 let .agentMessage(_, item),
                 let .notice(_, item):
                recordItem(item)
            case .compaction, .wakeup:
                break
            }
        }
        return best == UInt64.max ? 0 : best
    }
}
