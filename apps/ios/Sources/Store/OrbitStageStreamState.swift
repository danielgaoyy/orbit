import Foundation
import SwiftUI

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
    @Published public internal(set) var agentStage: FfiAgentStage? = nil
    @Published public internal(set) var agentStageHostId: String? = nil
    @Published public internal(set) var stageHasOlderTurns: Bool = false
    @Published public internal(set) var hasOlderHistory: Bool = false
    @Published public internal(set) var windowStartTurnIndex: UInt32 = 0
    @Published public internal(set) var oldestLoadedSeq: UInt64 = 0
    @Published public internal(set) var totalTurnCount: UInt32 = 0
    @Published public internal(set) var auxRevision: UInt64 = 0
    @Published public internal(set) var activeTurnKey: String? = nil
    @Published public internal(set) var pendingPlanApproval: FfiPendingPlanApproval? = nil
    @Published public internal(set) var isLoadingOlderTurns: Bool = false
    @Published public internal(set) var isStageHydrating: Bool = false
    @Published public internal(set) var activeStageLoadError: String? = nil
    /// Monotonic counter incremented whenever older-history turns are prepended so `StreamStageView`
    /// can compensate scroll offsets cleanly without mistaking tail streaming updates for prepends.
    @Published public internal(set) var prependCommitVersion: UInt64 = 0
    @Published public internal(set) var lastPrependAddedTurnCount: Int = 0

    private var olderTurnsLoadGeneration: UInt64 = 0

    public init() {}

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

    func setAgentStage(_ next: FfiAgentStage?) {
        switch (agentStage, next) {
        case (nil, nil):
            return
        case let (lhs?, rhs?):
            let sameSession = lhs.hostId == rhs.hostId
                && lhs.agent?.agentId == rhs.agent?.agentId
            if !sameSession {
                resetPaginationMetadata()
            }
            let unchanged = sameSession
                && lhs.revision == rhs.revision
                && lhs.agent?.statusLabel == rhs.agent?.statusLabel
                && lhs.agent?.isRunning == rhs.agent?.isRunning
                && lhs.agent?.isAwaitingPermission == rhs.agent?.isAwaitingPermission
                && lhs.turns.count == rhs.turns.count
                && lhs.turns.first?.key == rhs.turns.first?.key
                && lhs.turns.last?.key == rhs.turns.last?.key
                && lhs.latestSeq == rhs.latestSeq
                && lhs.pendingPermissions.count == rhs.pendingPermissions.count
                && lhs.pendingQuestions.count == rhs.pendingQuestions.count
                && lhs.sessionTurnDiffs.count == rhs.sessionTurnDiffs.count
                && lhs.insights.backgroundTasks.count == rhs.insights.backgroundTasks.count
            if unchanged {
                return
            }
            agentStage = rhs
            syncDerivedPaginationMetadata(from: rhs)
        case (_, nil):
            agentStage = nil
            resetPaginationMetadata()
        case (nil, let rhs?):
            resetPaginationMetadata()
            agentStage = rhs
            syncDerivedPaginationMetadata(from: rhs)
        }
    }

    func setAgentStageHostId(_ next: String?) {
        if agentStageHostId != next {
            agentStageHostId = next
        }
    }

    func setStageHasOlderTurns(_ next: Bool) {
        if stageHasOlderTurns != next {
            stageHasOlderTurns = next
        }
        if next && !hasOlderHistory {
            hasOlderHistory = true
        } else if !next && windowStartTurnIndex == 0 && !outlineProvesOlder && hasOlderHistory {
            hasOlderHistory = false
        }
    }

    func setHasOlderHistory(_ next: Bool) {
        if hasOlderHistory != next {
            hasOlderHistory = next
        }
    }

    func setIsLoadingOlderTurns(_ next: Bool) {
        if isLoadingOlderTurns != next {
            isLoadingOlderTurns = next
        }
    }

    func beginLoadingOlderTurns() -> UInt64 {
        olderTurnsLoadGeneration &+= 1
        if !isLoadingOlderTurns {
            isLoadingOlderTurns = true
        }
        return olderTurnsLoadGeneration
    }

    func endLoadingOlderTurns(generation: UInt64) {
        guard olderTurnsLoadGeneration == generation else { return }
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

    /// Applies an incremental `FfiAgentStagePrependDelta` cleanly:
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
        guard current.hostId == hostId else {
            return .ignored
        }

        let prevFirstKey = current.turns.first?.key ?? ""
        let prevTurnCount = current.turns.count
        let prevOldestSeq = effectiveOldestLoadedSeq

        var mergedTurns = current.turns
        let replaceHeadCount = min(Int(delta.replaceHeadCount), mergedTurns.count)
        if replaceHeadCount > 0 || !delta.prependedTurns.isEmpty {
            mergedTurns.replaceSubrange(0..<replaceHeadCount, with: delta.prependedTurns)
        }

        if !delta.tailChangedTurns.isEmpty {
            let tailFrom = min(Int(delta.tailReplaceFromTurnIndex), mergedTurns.count)
            mergedTurns.replaceSubrange(tailFrom..<mergedTurns.count, with: delta.tailChangedTurns)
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
        if mustApplyAux {
            auxRevision = delta.auxRevision
            pendingPlanApproval = delta.pendingPlanApproval
        }

        let nextStage = FfiAgentStage(
            revision: delta.revision,
            hostId: delta.hostId,
            agent: delta.agent ?? current.agent,
            turns: mergedTurns,
            pendingPermissions: nextPermissions,
            pendingQuestions: nextQuestions,
            sessionTurnDiffs: nextDiffs,
            insights: nextInsights,
            latestSeq: max(delta.latestSeq, current.latestSeq)
        )

        windowStartTurnIndex = delta.windowStartTurnIndex
        if delta.oldestLoadedSeq > 0 {
            oldestLoadedSeq = delta.oldestLoadedSeq
        } else if let first = mergedTurns.first {
            let derived = Self.earliestSeq(in: first)
            if derived > 0 { oldestLoadedSeq = derived }
        }
        totalTurnCount = delta.totalTurnCount
        activeTurnKey = delta.activeTurnKey

        let nextFirstKey = mergedTurns.first?.key ?? ""
        let headKeyChanged = !nextFirstKey.isEmpty && nextFirstKey != prevFirstKey
        let netAddedTurns = max(0, mergedTurns.count - prevTurnCount)
        let oldestSeqAdvanced = prevOldestSeq > 0 && oldestLoadedSeq > 0 && oldestLoadedSeq < prevOldestSeq

        agentStage = nextStage

        let effectiveOlder = delta.hasOlderHistory || delta.hasOlderTurns || delta.windowStartTurnIndex > 0 || outlineProvesOlder
        hasOlderHistory = effectiveOlder
        stageHasOlderTurns = delta.hasOlderTurns || delta.hasOlderHistory
        isLoadingOlderTurns = false

        if netAddedTurns > 0 || headKeyChanged || !delta.prependedTurns.isEmpty || oldestSeqAdvanced {
            lastPrependAddedTurnCount = netAddedTurns
            prependCommitVersion &+= 1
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
        guard let current = agentStage, current.hostId == hostId else {
            return 0
        }
        let existingKeys = Set(current.turns.map(\.key))
        let uniquePrefix = slice.filter { !existingKeys.contains($0.key) }

        var mergedTurns = uniquePrefix
        mergedTurns.append(contentsOf: current.turns)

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
                latestSeq: current.latestSeq
            )
            agentStage = nextStage
        }

        windowStartTurnIndex = newWindowStart
        if let first = mergedTurns.first {
            let derived = Self.earliestSeq(in: first)
            if derived > 0 && (oldestLoadedSeq == 0 || derived < oldestLoadedSeq) {
                oldestLoadedSeq = derived
            }
        }
        let effectiveOlder = newWindowStart > 0 || hasOlderHistory || outlineProvesOlder
        stageHasOlderTurns = newWindowStart > 0 || hasOlderHistory
        hasOlderHistory = effectiveOlder
        isLoadingOlderTurns = false

        if !uniquePrefix.isEmpty {
            lastPrependAddedTurnCount = uniquePrefix.count
            prependCommitVersion &+= 1
        }
        return uniquePrefix.count
    }

    private func resetPaginationMetadata() {
        olderTurnsLoadGeneration &+= 1
        isLoadingOlderTurns = false
        stageHasOlderTurns = false
        windowStartTurnIndex = 0
        oldestLoadedSeq = 0
        totalTurnCount = 0
        auxRevision = 0
        activeTurnKey = nil
        pendingPlanApproval = nil
        hasOlderHistory = false
        lastPrependAddedTurnCount = 0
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

    private static func earliestSeq(in turn: FfiStageTurn) -> UInt64 {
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

// MARK: - HarmonyOS 1:1 Parity Stage Pagination Helpers on OrbitIosStore

extension OrbitIosStore {

    /// Thin typed alias around Wave 0 `fetchStageTurnsSlice` for Parity Stage pagination.
    public func agentStageTurnsSliceParity(
        hostId: String,
        agentId: String,
        startTurnIndex: UInt32,
        count: UInt32
    ) async -> [FfiStageTurn] {
        await fetchStageTurnsSlice(
            hostId: hostId,
            agentId: agentId,
            startTurnIndex: startTurnIndex,
            count: count
        )
    }

    /// Thin typed alias around Wave 0 `previewRewindAgent` for Parity Stage rewind dialogs.
    public func previewRewindAgentParity(
        hostId: String? = nil,
        agentId: String? = nil,
        toSeq: UInt64
    ) async -> OrbitScopedOutcome<FfiRewindPreview> {
        guard let resolvedAgentId = agentId ?? selectedAgentId, !resolvedAgentId.isEmpty else {
            return .failure("No agent selected")
        }
        return await previewRewindAgent(hostId: hostId, agentId: resolvedAgentId, toSeq: toSeq)
    }

    /// Seamless 1-screen older-history pagination (`H-10`):
    /// 1. Pulls local cached slices (`localPageSize = 8` turns) via `fetchStageTurnsSlice` when `windowStartTurnIndex > 0`.
    /// 2. Queries `fetchStagePrependDelta` with `omitSessionDiffs: true` and `knownLatestSeq` (saving ~1 MB/page).
    /// 3. Dispatches `loadOlderAgentTimeline(..., limitEvents: 48)` for remote/replica history and applies the arriving
    ///    `FfiAgentStagePrependDelta` cleanly, falling back to `loadOlderStageTurns()` if `fallbackFull` is returned.
    public func loadOlderStagePrependParity(
        localPageSize: UInt32 = 8,
        remoteEventStep: UInt32 = 48
    ) async -> OrbitOlderStageLoadResult {
        guard !stageState.isLoadingOlderTurns,
              stageState.effectiveHasOlderHistory,
              let hostId = selectedHostId,
              let agentId = selectedAgentId,
              let scope = captureHostScope(hostId: hostId),
              let coreRef = self.core,
              let stage = stageState.agentStage,
              !stage.turns.isEmpty else {
            return .skipped
        }

        let loadGeneration = stageState.beginLoadingOlderTurns()
        defer {
            stageState.endLoadingOlderTurns(generation: loadGeneration)
        }

        // Path 1: Local cached turn window slice (`windowStartTurnIndex > 0`) — zero network roundtrip.
        if stageState.windowStartTurnIndex > 0 {
            let currentWindowStart = stageState.windowStartTurnIndex
            let start = currentWindowStart > localPageSize ? (currentWindowStart - localPageSize) : 0
            let count = currentWindowStart - start
            if count > 0 {
                let slice = await fetchStageTurnsSlice(
                    hostId: hostId,
                    agentId: agentId,
                    startTurnIndex: start,
                    count: count
                )
                guard !Task.isCancelled, isScopeCurrent(scope), selectedAgentId == agentId else {
                    return .skipped
                }
                let prevFirstKey = stage.turns.first?.key ?? ""
                let added = stageState.applyPrependedTurnSlice(slice, newWindowStart: start, hostId: hostId)
                let nextFirstKey = stageState.agentStage?.turns.first?.key ?? ""
                return .prepended(
                    turnsAdded: added,
                    headKeyChanged: !nextFirstKey.isEmpty && nextFirstKey != prevFirstKey,
                    oldestSeqAdvanced: added > 0,
                    hasOlderHistory: stageState.effectiveHasOlderHistory
                )
            }
        }

        // Helper to build a lightweight prepend request (`omitSessionDiffs: true` + `knownLatestSeq`).
        func buildPrependRequest(from currentStage: FfiAgentStage) -> FfiAgentStagePrependRequest {
            let turns = currentStage.turns
            return FfiAgentStagePrependRequest(
                hostId: hostId,
                agentId: agentId,
                sinceRevision: currentStage.revision,
                sinceAuxRevision: stageState.auxRevision > 0 ? stageState.auxRevision : nil,
                knownFirstTurnKey: turns.first?.key ?? "",
                knownSecondTurnKey: turns.count > 1 ? turns[1].key : "",
                knownTailTurnKey: turns.last?.key ?? "",
                knownTurnCount: UInt32(turns.count),
                knownLatestSeq: currentStage.latestSeq > 0 ? currentStage.latestSeq : nil,
                omitSessionDiffs: true
            )
        }

        let prevRevision = stage.revision
        let prevOldestSeq = stageState.effectiveOldestLoadedSeq

        // Path 2: Probe `fetchStagePrependDelta` immediately in case local replica already expanded.
        if let immediateDelta = await fetchStagePrependDelta(buildPrependRequest(from: stage)) {
            guard !Task.isCancelled, isScopeCurrent(scope), selectedAgentId == agentId else {
                return .skipped
            }
            if !immediateDelta.fallbackFull {
                let hasLocalWindow = immediateDelta.windowStartTurnIndex > 0 && stageState.windowStartTurnIndex == 0
                if hasLocalWindow {
                    stageState.windowStartTurnIndex = immediateDelta.windowStartTurnIndex
                    stageState.setHasOlderHistory(true)
                    stageState.endLoadingOlderTurns(generation: loadGeneration)
                    return await loadOlderStagePrependParity(
                        localPageSize: localPageSize,
                        remoteEventStep: remoteEventStep
                    )
                }
                let hasImmediateHeadProgress = !immediateDelta.prependedTurns.isEmpty
                    || (prevOldestSeq > 0 && immediateDelta.oldestLoadedSeq > 0 && immediateDelta.oldestLoadedSeq < prevOldestSeq)
                if hasImmediateHeadProgress {
                    if case let .applied(added, headChanged, seqAdvanced, hasOlder) = stageState.applyPrependDelta(immediateDelta, hostId: hostId) {
                        return .prepended(
                            turnsAdded: added,
                            headKeyChanged: headChanged,
                            oldestSeqAdvanced: seqAdvanced,
                            hasOlderHistory: hasOlder
                        )
                    }
                }
            }
        }

        guard !Task.isCancelled, isScopeCurrent(scope), selectedAgentId == agentId else {
            return .skipped
        }

        // Path 3: Request remote/replica older timeline page (`48` events = ~1 screen granularity).
        let dispatched: Bool = await Task.detached(priority: .userInitiated) {
            coreRef.loadOlderAgentTimeline(
                hostId: hostId,
                agentId: agentId,
                limitEvents: remoteEventStep
            )
        }.value

        guard !Task.isCancelled, isScopeCurrent(scope), selectedAgentId == agentId else {
            return .skipped
        }

        if !dispatched {
            if stageState.effectiveOldestLoadedSeq <= 1 && !stageState.outlineProvesOlder {
                stageState.setHasOlderHistory(false)
                stageState.setStageHasOlderTurns(false)
                return .noMoreHistory
            }
            return .noProgress(hasOlderHistory: stageState.effectiveHasOlderHistory)
        }

        // Await the arriving history page cleanly via bounded `fetchStagePrependDelta` checks
        // (up to ~4.8s), returning immediately as soon as the core updates revision/oldestSeq.
        let maxAttempts = 48
        for _ in 0..<maxAttempts {
            guard !Task.isCancelled else {
                return .skipped
            }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                return .skipped
            }
            guard !Task.isCancelled, isScopeCurrent(scope), selectedAgentId == agentId else {
                return .skipped
            }
            guard let liveStage = stageState.agentStage else {
                return .skipped
            }
            guard let delta = await fetchStagePrependDelta(buildPrependRequest(from: liveStage)) else {
                guard !Task.isCancelled else {
                    return .skipped
                }
                continue
            }
            guard !Task.isCancelled, isScopeCurrent(scope), selectedAgentId == agentId else {
                return .skipped
            }
            if delta.fallbackFull {
                stageState.endLoadingOlderTurns(generation: loadGeneration)
                loadOlderStageTurns()
                return .fallbackDispatched
            }
            let revisionAdvanced = delta.revision > prevRevision
            let oldestAdvanced = prevOldestSeq > 0 && delta.oldestLoadedSeq > 0 && delta.oldestLoadedSeq < prevOldestSeq
            let hasPrepended = !delta.prependedTurns.isEmpty
            let reachedEnd = !delta.hasOlderHistory && !delta.hasOlderTurns && !stageState.outlineProvesOlder
            if revisionAdvanced || oldestAdvanced || hasPrepended || reachedEnd {
                if case let .applied(added, headChanged, seqAdvanced, hasOlder) = stageState.applyPrependDelta(delta, hostId: hostId) {
                    if added > 0 || headChanged || seqAdvanced {
                        return .prepended(
                            turnsAdded: added,
                            headKeyChanged: headChanged,
                            oldestSeqAdvanced: seqAdvanced,
                            hasOlderHistory: hasOlder
                        )
                    }
                    return hasOlder ? .noProgress(hasOlderHistory: true) : .noMoreHistory
                }
            }
        }

        return .noProgress(hasOlderHistory: stageState.effectiveHasOlderHistory)
    }
}

/// Isolated high-frequency observable slice for interactive PTY frames and scrollback history.
@MainActor
public final class OrbitTerminalState: ObservableObject {
    @Published public internal(set) var terminalScreen: FfiTerminalScreen? = nil
    /// Per-terminalId rolling scrollback text history (up to 5,000 lines per session).
    @Published public internal(set) var scrollbackByTerminalId: [String: [String]] = [:]

    private let maxScrollbackLines = 5000

    public init() {}

    public func scrollbackLines(for terminalId: String?) -> [String] {
        guard let tid = terminalId, !tid.isEmpty else { return [] }
        return scrollbackByTerminalId[tid] ?? []
    }

    func clearScrollback(for terminalId: String) {
        if scrollbackByTerminalId[terminalId] != nil {
            scrollbackByTerminalId.removeValue(forKey: terminalId)
        }
    }

    func setTerminalScreen(_ next: FfiTerminalScreen?, terminalId: String? = nil, coreScrollback: [String]? = nil) {
        if let screen = next, let tid = terminalId, !tid.isEmpty {
            if let coreScrollback, !coreScrollback.isEmpty {
                ingestCoreScrollback(coreScrollback, screen: screen, terminalId: tid)
            } else {
                ingestScreenIntoScrollback(screen, terminalId: tid)
            }
        }
        if terminalScreen != next {
            terminalScreen = next
        }
    }

    private func ingestCoreScrollback(_ coreScrollback: [String], screen: FfiTerminalScreen, terminalId tid: String) {
        var visibleLines: [String] = screen.rowsData.map { row in
            row.spans
                .map(\.text)
                .joined()
                .replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        while let last = visibleLines.last, last.isEmpty {
            visibleLines.removeLast()
        }
        var combined = coreScrollback
        combined.append(contentsOf: visibleLines)
        if combined.count > maxScrollbackLines {
            combined = Array(combined.suffix(maxScrollbackLines))
        }
        if scrollbackByTerminalId[tid] != combined {
            scrollbackByTerminalId[tid] = combined
        }
    }

    /// Extract visible screen lines (trimmed trailing whitespace) and append any scrolled-off prefix
    /// or novel tail lines to a bounded ring buffer so users can scroll back and copy full history.
    private func ingestScreenIntoScrollback(_ screen: FfiTerminalScreen, terminalId tid: String) {
        guard !tid.isEmpty, !screen.rowsData.isEmpty else { return }

        var visibleLines: [String] = screen.rowsData.map { row in
            row.spans
                .map(\.text)
                .joined()
                .replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        while let last = visibleLines.last, last.isEmpty {
            visibleLines.removeLast()
        }
        guard !visibleLines.isEmpty else { return }

        let prior = scrollbackByTerminalId[tid] ?? []
        let updated = OrbitTerminalScrollbackLogic.merge(
            history: prior,
            visibleLines: visibleLines,
            windowRows: Int(screen.rows),
            maxLines: maxScrollbackLines
        )
        if scrollbackByTerminalId[tid] != updated {
            scrollbackByTerminalId[tid] = updated
        }
    }
}
