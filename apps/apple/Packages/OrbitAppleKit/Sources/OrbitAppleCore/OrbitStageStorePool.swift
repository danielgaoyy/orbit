import Foundation
import Observation
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Pooled Per-Session Observable Stage Store (Concurrent Stage + Subagent/Peer Isolation)

/// `@MainActor @Observable` transcript & decision store scoped strictly to a single
/// `(hostId, agentId)` session. Multiple `OrbitStageStore` instances can stay live concurrently
/// (e.g., Main Stage + inline Subagent/Peer pane on iPhone Duo, iPad Split, or macOS) without
/// clobbering revisions, scroll state, or pagination cursors.
@MainActor
@Observable
public final class OrbitStageStore {
    public let scope: OrbitSessionScopeKey

    public private(set) var stage: FfiAgentStage?
    public private(set) var revision: UInt64 = 0
    public private(set) var auxRevision: UInt64 = 0
    public private(set) var windowStartTurnIndex: UInt32 = 0
    public private(set) var totalTurnCount: UInt32 = 0
    public private(set) var hasOlderTurns: Bool = false
    public private(set) var hasOlderHistory: Bool = false
    public private(set) var oldestLoadedSeq: UInt64 = 0
    public private(set) var activeTurnKey: String?
    public private(set) var pendingPlanApproval: FfiPendingPlanApproval?
    public private(set) var isHydrating: Bool = false
    public private(set) var isLoadingOlderTurns: Bool = false
    public private(set) var loadError: String?
    public private(set) var prependCommitVersion: UInt64 = 0
    public private(set) var lastPrependAddedTurnCount: Int = 0
    public internal(set) var lastAccessedMs: Int64

    @ObservationIgnored
    private var deltaGeneration: UInt64 = 0
    @ObservationIgnored
    private var prependGeneration: UInt64 = 0

    public init(scope: OrbitSessionScopeKey, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.scope = scope
        self.lastAccessedMs = nowMs
    }

    public var turns: [FfiStageTurn] {
        stage?.turns ?? []
    }

    public var effectiveHasOlderHistory: Bool {
        hasOlderTurns || hasOlderHistory
    }

    /// Replaces the entire stage snapshot (full hydration / reset).
    public func applyFullStage(_ next: FfiAgentStage) {
        deltaGeneration &+= 1
        prependGeneration &+= 1
        stage = next
        revision = next.revision
        auxRevision = 0
        pendingPlanApproval = next.pendingPlanApproval
        totalTurnCount = UInt32(next.turns.count)
        windowStartTurnIndex = 0
        hasOlderTurns = false
        hasOlderHistory = false
        oldestLoadedSeq = next.turns.first.map { Self.earliestSeq(in: $0) } ?? 0
        activeTurnKey = nil
        loadError = nil
        isHydrating = false
        isLoadingOlderTurns = false
    }

    private static func earliestSeq(in turn: FfiStageTurn) -> UInt64 {
        if turn.anchorSeq > 0 {
            return turn.anchorSeq
        }
        return 0
    }

    /// Applies an incremental `FfiAgentStageDelta`, matching `OrbitStageStreamState` & Rust SSOT
    /// window-local indexing (`replaceFromTurnIndex` is already local to the current window).
    /// Returns `false` if window drift or out-of-range indexing requires a full reset pull.
    @discardableResult
    public func applyDelta(_ delta: FfiAgentStageDelta, isFullRead: Bool = false) -> Bool {
        guard delta.hostId == scope.hostId,
              delta.agent.map({ $0.agentId == scope.agentId }) ?? true else {
            return true
        }
        let existing = stage
        if !isFullRead && !delta.reset, let existing {
            if delta.revision < existing.revision {
                return true
            }
            if delta.windowStartTurnIndex != windowStartTurnIndex
                || Int(delta.replaceFromTurnIndex) > existing.turns.count {
                return false
            }
        }

        let canIncremental = !isFullRead && !delta.reset && existing != nil
            && Int(delta.replaceFromTurnIndex) <= (existing?.turns.count ?? 0)
        let mergedTurns: [FfiStageTurn]
        if canIncremental, let currentTurns = existing?.turns {
            var updated = Array(currentTurns.prefix(Int(delta.replaceFromTurnIndex)))
            updated.append(contentsOf: delta.changedTurns)
            mergedTurns = updated
        } else {
            mergedTurns = delta.changedTurns
        }

        let reuseAux = canIncremental && delta.auxUnchanged && delta.auxRevision == auxRevision
        let permissions = reuseAux ? (existing?.pendingPermissions ?? delta.pendingPermissions) : delta.pendingPermissions
        let questions = reuseAux ? (existing?.pendingQuestions ?? delta.pendingQuestions) : delta.pendingQuestions
        let diffs = reuseAux ? (existing?.sessionTurnDiffs ?? delta.sessionTurnDiffs) : delta.sessionTurnDiffs
        let insights = reuseAux ? (existing?.insights ?? delta.insights) : delta.insights
        let planApproval = reuseAux ? existing?.pendingPlanApproval : delta.pendingPlanApproval

        stage = FfiAgentStage(
            revision: delta.revision,
            hostId: delta.hostId,
            agent: delta.agent ?? existing?.agent,
            turns: mergedTurns,
            pendingPermissions: permissions,
            pendingQuestions: questions,
            sessionTurnDiffs: diffs,
            insights: insights,
            latestSeq: delta.latestSeq,
            pendingPlanApproval: planApproval
        )
        revision = delta.revision
        if !reuseAux {
            auxRevision = delta.auxRevision
            pendingPlanApproval = delta.pendingPlanApproval
        }
        windowStartTurnIndex = delta.windowStartTurnIndex
        totalTurnCount = delta.totalTurnCount
        hasOlderTurns = delta.hasOlderTurns
        hasOlderHistory = delta.hasOlderHistory
        if delta.oldestLoadedSeq > 0 {
            oldestLoadedSeq = delta.oldestLoadedSeq
        } else if let first = mergedTurns.first {
            let derived = Self.earliestSeq(in: first)
            if derived > 0 { oldestLoadedSeq = derived }
        }
        activeTurnKey = delta.activeTurnKey
        loadError = nil
        isHydrating = false
        return true
    }

    /// Applies an incremental older-history `FfiAgentStagePrependDelta`, matching Rust SSOT
    /// post-head-replace indexing (`replaceHeadCount`, then `tailReplaceFromTurnIndex`).
    /// Returns `false` if the Rust core requested `fallbackFull` or bounds drift requires full pull.
    @discardableResult
    public func applyPrependDelta(_ delta: FfiAgentStagePrependDelta) -> Bool {
        guard !delta.fallbackFull, let existing = stage else {
            return false
        }
        guard delta.hostId == scope.hostId,
              delta.agent.map({ $0.agentId == scope.agentId }) ?? true else {
            return true
        }
        guard delta.revision >= existing.revision else {
            return true
        }

        var merged = existing.turns
        let replaceHeadCount = Int(delta.replaceHeadCount)
        guard replaceHeadCount <= merged.count else {
            return false
        }
        if replaceHeadCount > 0 || !delta.prependedTurns.isEmpty {
            merged.replaceSubrange(0..<replaceHeadCount, with: delta.prependedTurns)
        }
        if !delta.tailChangedTurns.isEmpty {
            let tailFrom = Int(delta.tailReplaceFromTurnIndex)
            guard tailFrom <= merged.count else {
                return false
            }
            merged.replaceSubrange(tailFrom..<merged.count, with: delta.tailChangedTurns)
        }

        let reuseAux = delta.auxUnchanged && delta.auxRevision == auxRevision
        let permissions = reuseAux ? existing.pendingPermissions : delta.pendingPermissions
        let questions = reuseAux ? existing.pendingQuestions : delta.pendingQuestions
        let diffs = reuseAux ? existing.sessionTurnDiffs : (delta.sessionTurnDiffs.isEmpty ? existing.sessionTurnDiffs : delta.sessionTurnDiffs)
        let insights = reuseAux ? existing.insights : delta.insights
        let planApproval = reuseAux ? existing.pendingPlanApproval : delta.pendingPlanApproval

        let addedCount = max(0, merged.count - existing.turns.count)
        stage = FfiAgentStage(
            revision: delta.revision,
            hostId: delta.hostId,
            agent: delta.agent ?? existing.agent,
            turns: merged,
            pendingPermissions: permissions,
            pendingQuestions: questions,
            sessionTurnDiffs: diffs,
            insights: insights,
            latestSeq: max(delta.latestSeq, existing.latestSeq),
            pendingPlanApproval: planApproval
        )
        revision = delta.revision
        if !reuseAux {
            auxRevision = delta.auxRevision
            pendingPlanApproval = delta.pendingPlanApproval
        }
        windowStartTurnIndex = delta.windowStartTurnIndex
        totalTurnCount = delta.totalTurnCount
        hasOlderTurns = delta.hasOlderTurns
        hasOlderHistory = delta.hasOlderHistory
        if delta.oldestLoadedSeq > 0 {
            oldestLoadedSeq = delta.oldestLoadedSeq
        } else if let first = merged.first {
            let derived = Self.earliestSeq(in: first)
            if derived > 0 { oldestLoadedSeq = derived }
        }
        activeTurnKey = delta.activeTurnKey
        if addedCount > 0 {
            lastPrependAddedTurnCount = addedCount
            prependCommitVersion &+= 1
        }
        return true
    }

    /// Pulls the latest incremental delta off the main thread with generation & cursor-drift guarding.
    public func refreshDelta(
        core: OrbitMobileCore,
        executor: OrbitCoreExecutor = .shared,
        turnLimit: UInt32? = nil,
        forceFull: Bool = false,
        lane: OrbitCoreLane = .userInteractive,
        retryBudget: Int = 2
    ) async {
        deltaGeneration &+= 1
        let gen = deltaGeneration
        if stage == nil {
            isHydrating = true
        }
        let isFull = forceFull || stage == nil
        let capturedRevision = revision
        let capturedWindowStart = windowStartTurnIndex
        let capturedAuxRevision = auxRevision
        let capturedPrependVersion = prependCommitVersion

        let req = FfiAgentStageDeltaRequest(
            hostId: scope.hostId,
            agentId: scope.agentId,
            sinceRevision: isFull ? 0 : capturedRevision,
            sinceAuxRevision: (!isFull && capturedAuxRevision > 0) ? capturedAuxRevision : nil,
            turnLimit: turnLimit,
            sinceWindowStartTurnIndex: isFull ? nil : capturedWindowStart
        )
        let delta = await executor.run(lane: lane) {
            core.agentStageDeltaRequest(req: req)
        }
        guard deltaGeneration == gen else { return }

        // Guard against concurrent `loadOlderTurns` / state mutations that occurred while awaiting FFI.
        if !isFull && (revision != capturedRevision
            || windowStartTurnIndex != capturedWindowStart
            || auxRevision != capturedAuxRevision
            || prependCommitVersion != capturedPrependVersion) {
            if retryBudget > 0 {
                await refreshDelta(
                    core: core,
                    executor: executor,
                    turnLimit: turnLimit,
                    forceFull: false,
                    lane: lane,
                    retryBudget: retryBudget - 1
                )
            }
            return
        }

        if !applyDelta(delta, isFullRead: isFull) && !isFull && retryBudget > 0 {
            await refreshDelta(
                core: core,
                executor: executor,
                turnLimit: turnLimit,
                forceFull: true,
                lane: lane,
                retryBudget: retryBudget - 1
            )
        }
    }

    /// Loads an older history page using the O(K) prepend delta contract, verifying all 4 cursor
    /// invariants across `await` and falling back cleanly if the core requests `fallbackFull`.
    public func loadOlderTurns(
        core: OrbitMobileCore,
        executor: OrbitCoreExecutor = .shared,
        lane: OrbitCoreLane = .userInitiated
    ) async {
        guard effectiveHasOlderHistory, !isLoadingOlderTurns, let existing = stage else { return }
        prependGeneration &+= 1
        let gen = prependGeneration
        isLoadingOlderTurns = true
        defer {
            if prependGeneration == gen {
                isLoadingOlderTurns = false
            }
        }

        let capturedRevision = revision
        let capturedWindowStart = windowStartTurnIndex
        let capturedAuxRevision = auxRevision
        let capturedPrependVersion = prependCommitVersion
        let currentTurns = existing.turns

        let req = FfiAgentStagePrependRequest(
            hostId: scope.hostId,
            agentId: scope.agentId,
            sinceRevision: capturedRevision,
            sinceAuxRevision: capturedAuxRevision > 0 ? capturedAuxRevision : nil,
            knownFirstTurnKey: currentTurns.first?.key ?? "",
            knownSecondTurnKey: currentTurns.count > 1 ? currentTurns[1].key : "",
            knownTailTurnKey: currentTurns.last?.key ?? "",
            knownTurnCount: UInt32(currentTurns.count),
            knownLatestSeq: existing.latestSeq,
            omitSessionDiffs: true
        )
        let delta = await executor.run(lane: lane) {
            core.agentStagePrependDelta(req: req)
        }
        guard prependGeneration == gen else { return }

        let drifted = revision != capturedRevision
            || windowStartTurnIndex != capturedWindowStart
            || auxRevision != capturedAuxRevision
            || prependCommitVersion != capturedPrependVersion
        if drifted || !applyPrependDelta(delta) {
            await refreshDelta(core: core, executor: executor, forceFull: true, lane: .userInitiated)
        }
    }
}

/// Bounded LRU pool of `OrbitStageStore` instances keyed by `(hostId, agentId)`.
/// Keeps active Main Stage + concurrent Subagent/Peer panes isolated while capping memory.
@MainActor
@Observable
public final class OrbitStageStorePool {
    nonisolated public static let defaultMaxActiveStores: Int = 12

    public let maxActiveStores: Int
    public private(set) var storesByScope: [OrbitSessionScopeKey: OrbitStageStore] = [:]
    public private(set) var pinnedScopes: Set<OrbitSessionScopeKey> = []

    @ObservationIgnored
    private let clockMs: () -> Int64

    public init(
        maxActiveStores: Int = OrbitStageStorePool.defaultMaxActiveStores,
        clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.maxActiveStores = max(2, maxActiveStores)
        self.clockMs = clockMs
    }

    public func existingStore(for scope: OrbitSessionScopeKey) -> OrbitStageStore? {
        guard scope.isValid else { return nil }
        return storesByScope[scope]
    }

    @discardableResult
    public func store(for scope: OrbitSessionScopeKey) -> OrbitStageStore {
        let now = clockMs()
        guard scope.isValid else {
            return OrbitStageStore(scope: scope, nowMs: now)
        }
        if let existing = storesByScope[scope] {
            existing.lastAccessedMs = now
            return existing
        }
        let created = OrbitStageStore(scope: scope, nowMs: now)
        storesByScope[scope] = created
        evictIfNeeded(protecting: scope)
        return created
    }

    /// Marks a scope as visibly mounted (e.g., Main Stage or open inline Subagent pane) so LRU
    /// eviction never tears down a live visible pane.
    public func pin(_ scope: OrbitSessionScopeKey) {
        guard scope.isValid else { return }
        pinnedScopes.insert(scope)
        storesByScope[scope]?.lastAccessedMs = clockMs()
    }

    public func unpin(_ scope: OrbitSessionScopeKey) {
        pinnedScopes.remove(scope)
        evictIfNeeded(protecting: nil)
    }

    public func evict(_ scope: OrbitSessionScopeKey) {
        pinnedScopes.remove(scope)
        storesByScope.removeValue(forKey: scope)
    }

    /// Trims unpinned cached stage stores under OS memory warnings.
    public func trimForMemoryPressure(keeping extraProtected: Set<OrbitSessionScopeKey> = []) {
        let protected = pinnedScopes.union(extraProtected)
        storesByScope = storesByScope.filter { protected.contains($0.key) }
    }

    /// Pulls incremental deltas only for currently pooled (mounted/warm) stage scopes invalidated
    /// by a coalesced `OrbitCoreInvalidationBatch`.
    public func applyInvalidation(
        _ batch: OrbitCoreInvalidationBatch,
        core: OrbitMobileCore,
        executor: OrbitCoreExecutor = .shared
    ) async {
        for timelineKey in batch.timelines.keys {
            let scope = OrbitSessionScopeKey(hostId: timelineKey.hostId, agentId: timelineKey.agentId)
            guard let targetStore = storesByScope[scope] else { continue }
            await targetStore.refreshDelta(core: core, executor: executor)
        }
    }

    private func evictIfNeeded(protecting justCreated: OrbitSessionScopeKey?) {
        guard storesByScope.count > maxActiveStores else { return }
        let candidates = storesByScope
            .filter { key, _ in
                key != justCreated && !pinnedScopes.contains(key)
            }
            .sorted { lhs, rhs in
                if lhs.value.lastAccessedMs != rhs.value.lastAccessedMs {
                    return lhs.value.lastAccessedMs < rhs.value.lastAccessedMs
                }
                return lhs.key.storageKey < rhs.key.storageKey
            }
        let overflow = storesByScope.count - maxActiveStores
        for entry in candidates.prefix(overflow) {
            storesByScope.removeValue(forKey: entry.key)
        }
    }
}
