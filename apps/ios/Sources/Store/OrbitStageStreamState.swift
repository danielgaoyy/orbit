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
    @Published public internal(set) var agentStage: FfiAgentStage? = nil {
        didSet {
            if !isRestoringCachedSnapshot {
                rebuildCachedFlattenedRows()
            }
        }
    }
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
    /// Monotonic counter incremented when the user submits a prompt so Stage scrolls to bottom cleanly.
    @Published public internal(set) var userPromptSubmittedVersion: UInt64 = 0

    private var olderTurnsLoadGeneration: UInt64 = 0
    private var isRestoringCachedSnapshot = false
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
        cachedFlattenedRows = snap.flattenedRows
        cachedRowIndexById = snap.rowIndexById
        rowsVersion &+= 1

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

    // StageDisplayRow is module-internal; the Stage view consumes this cache directly.
    private(set) var cachedFlattenedRows: [StageDisplayRow] = []
    public private(set) var cachedRowIndexById: [String: Int] = [:]
    /// Monotonic revision incremented strictly when `cachedFlattenedRows` changes,
    /// enabling O(1) `StageFlattenedRowsList.==` during 20–40 Hz streaming updates.
    public private(set) var rowsVersion: UInt64 = 0
    private var cachedTurnSlices: [[StageDisplayRow]] = []
    private var cachedFirstStepBearingTurnKey: String? = nil
    private var pendingIncrementalReplaceFromTurnIndex: Int? = nil

    internal func setIncrementalReplaceHint(fromTurnIndex: Int?) {
        pendingIncrementalReplaceFromTurnIndex = fromTurnIndex
    }

    private struct ProjectionOptions: Equatable {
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
    private var projectionOptions = ProjectionOptions()
    private var lastFlattenedTurns: [FfiStageTurn] = []
    private var lastFlattenedOptions: ProjectionOptions? = nil

    internal func refreshFlattenedRowsForLocaleChange() {
        clearSessionCache()
        let nextLang = OrbitL10n.resolvedLanguageCode
        guard projectionOptions.languageCode != nextLang || lastFlattenedOptions?.languageCode != nextLang else {
            return
        }
        projectionOptions.languageCode = nextLang
        let turns = agentStage?.turns ?? []
        guard !turns.isEmpty else {
            lastFlattenedOptions = projectionOptions
            return
        }
        let (nextSlices, nextRows, firstStepKey) = Self.flattenAllSlices(turns: turns, options: projectionOptions)
        lastFlattenedTurns = turns
        lastFlattenedOptions = projectionOptions
        cachedTurnSlices = nextSlices
        cachedFirstStepBearingTurnKey = firstStepKey
        pendingIncrementalReplaceFromTurnIndex = nil
        objectWillChange.send()
        cachedFlattenedRows = nextRows
        cachedRowIndexById = Self.buildRowIndexById(nextRows)
        rowsVersion &+= 1
    }

    internal func prepareProjectionOptions(
        isLatestTurnActive: Bool,
        activeTurnKey: String? = nil,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool,
        stepDisplayMode: OrbitStepDisplayMode,
        isPersonalAgentSession: Bool
    ) {
        projectionOptions = ProjectionOptions(
            isLatestTurnActive: isLatestTurnActive,
            activeTurnKey: activeTurnKey,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgentSession: isPersonalAgentSession
        )
    }

    public func updateCachedFlattenedRows(
        isLatestTurnActive: Bool,
        activeTurnKey: String? = nil,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool,
        stepDisplayMode: OrbitStepDisplayMode,
        isPersonalAgentSession: Bool
    ) {
        let options = ProjectionOptions(
            isLatestTurnActive: isLatestTurnActive,
            activeTurnKey: activeTurnKey,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgentSession: isPersonalAgentSession
        )
        guard options != projectionOptions || lastFlattenedOptions != options else { return }
        projectionOptions = options
        let turns = agentStage?.turns ?? []
        if turns.isEmpty {
            lastFlattenedTurns = []
            lastFlattenedOptions = options
            cachedTurnSlices = []
            cachedFirstStepBearingTurnKey = nil
            pendingIncrementalReplaceFromTurnIndex = nil
            if !cachedFlattenedRows.isEmpty {
                objectWillChange.send()
                cachedFlattenedRows = []
                cachedRowIndexById = [:]
                rowsVersion &+= 1
            }
            return
        }
        let didChange = applyIncrementalOrFullFlatten(turns: turns, options: options, replaceHint: nil, emitWillChange: true)
        _ = didChange
    }

    private func rebuildCachedFlattenedRows() {
        let options = projectionOptions
        let turns = agentStage?.turns ?? []
        let hint = pendingIncrementalReplaceFromTurnIndex
        pendingIncrementalReplaceFromTurnIndex = nil
        if turns.isEmpty {
            lastFlattenedTurns = []
            lastFlattenedOptions = options
            cachedTurnSlices = []
            cachedFirstStepBearingTurnKey = nil
            if !cachedFlattenedRows.isEmpty {
                cachedFlattenedRows = []
                rowsVersion &+= 1
            }
            if !cachedRowIndexById.isEmpty { cachedRowIndexById = [:] }
            return
        }
        // Check tail turn first so 20-40 Hz streaming deltas reject immediately without scanning earlier turns,
        // while aux-only stage updates skip full transcript re-flattening completely.
        if lastFlattenedOptions == options,
           lastFlattenedTurns.count == turns.count,
           lastFlattenedTurns.last == turns.last,
           lastFlattenedTurns.first == turns.first,
           lastFlattenedTurns.dropFirst().dropLast().elementsEqual(turns.dropFirst().dropLast()) {
            return
        }
        _ = applyIncrementalOrFullFlatten(turns: turns, options: options, replaceHint: hint, emitWillChange: false)
    }

    /// Re-flattens only mutated tail turns when the leading turn prefix & global projection options
    /// are unchanged, falling back to full slice rebuild on prepends / session switches / mode changes.
    private func applyIncrementalOrFullFlatten(
        turns: [FfiStageTurn],
        options: ProjectionOptions,
        replaceHint: Int?,
        emitWillChange: Bool
    ) -> Bool {
        if let prevOpts = lastFlattenedOptions,
           prevOpts.matchesGlobalFields(of: options),
           !lastFlattenedTurns.isEmpty,
           cachedTurnSlices.count == lastFlattenedTurns.count,
           lastFlattenedTurns.first?.key == turns.first?.key {
            let oldCount = lastFlattenedTurns.count
            let tailStart: Int? = {
                if let hint = replaceHint, hint > 0, hint <= oldCount, hint <= turns.count,
                   lastFlattenedTurns[hint - 1].key == turns[hint - 1].key {
                    // If turn count changed or last-turn-only options changed, also re-flatten old last turn.
                    return min(hint, oldCount - 1)
                }
                if prevOpts != options && oldCount == turns.count && lastFlattenedTurns.last?.key == turns.last?.key {
                    // Only `isLatestTurnActive` / `agentStatusLabel` / `hasLiveBackgroundTasks` changed -> last turn only!
                    let prefixEnd = oldCount - 1
                    if prefixEnd > 0 && lastFlattenedTurns.prefix(prefixEnd).elementsEqual(turns.prefix(prefixEnd)) {
                        return prefixEnd
                    }
                }
                // Check common single-tail-turn streaming delta when no explicit hint was supplied.
                let minCount = min(oldCount, turns.count)
                if minCount >= 2 {
                    var prefix = 0
                    let maxPrefix = minCount - 1
                    while prefix < maxPrefix && lastFlattenedTurns[prefix].key == turns[prefix].key && lastFlattenedTurns[prefix] == turns[prefix] {
                        prefix += 1
                    }
                    if prefix > 0 {
                        return prefix
                    }
                }
                return nil
            }()

            if let rebuildFrom = tailStart, rebuildFrom > 0, rebuildFrom <= oldCount, rebuildFrom <= turns.count {
                let prefixContainsCachedStepKey = cachedFirstStepBearingTurnKey.map { cachedKey in
                    lastFlattenedTurns.prefix(rebuildFrom).contains(where: { $0.key == cachedKey })
                } ?? false
                let nextFirstStepKey: String? = prefixContainsCachedStepKey
                    ? cachedFirstStepBearingTurnKey
                    : OrbitStageRowBuilder.firstStepBearingTurnKey(
                        in: turns,
                        isPersonalAgentSession: options.isPersonalAgentSession
                    )
                // Valid if `firstStepBearingTurnKey` lives in the unchanged prefix or resolves to the same key.
                let stepKeyStable = prefixContainsCachedStepKey || cachedFirstStepBearingTurnKey == nextFirstStepKey

                if stepKeyStable {
                    let droppedRowCount = cachedTurnSlices[rebuildFrom...].reduce(0) { $0 + $1.count }
                    let keptRowCount = max(0, cachedFlattenedRows.count - droppedRowCount)
                    var nextIndexById = cachedRowIndexById
                    for row in cachedFlattenedRows[keptRowCount...] {
                        nextIndexById.removeValue(forKey: row.id)
                    }
                    let newTailSlices = OrbitStageRowBuilder.flattenTurnRange(
                        turns: turns,
                        fromTurnIndex: rebuildFrom,
                        isLatestTurnActive: options.isLatestTurnActive,
                        activeTurnKey: options.activeTurnKey,
                        agentStatusLabel: options.agentStatusLabel,
                        hasLiveBackgroundTasks: options.hasLiveBackgroundTasks,
                        stepDisplayMode: options.stepDisplayMode,
                        isPersonalAgentSession: options.isPersonalAgentSession,
                        firstStepBearingTurnKeyOverride: nextFirstStepKey,
                        hasFirstStepBearingOverride: true,
                        hasPriorRows: keptRowCount > 0,
                        existingIdLookup: { nextIndexById[$0] != nil }
                    )
                    var newTailRows: [StageDisplayRow] = []
                    newTailRows.reserveCapacity(newTailSlices.reduce(0) { $0 + $1.count })
                    for slice in newTailSlices {
                        newTailRows.append(contentsOf: slice)
                    }
                    lastFlattenedTurns = turns
                    lastFlattenedOptions = options
                    cachedFirstStepBearingTurnKey = nextFirstStepKey

                    let oldTailSlice = cachedFlattenedRows[keptRowCount...]
                    if oldTailSlice.count == newTailRows.count && oldTailSlice.elementsEqual(newTailRows) {
                        cachedTurnSlices.replaceSubrange(rebuildFrom..., with: newTailSlices)
                        return false
                    }
                    if emitWillChange {
                        objectWillChange.send()
                    }
                    cachedTurnSlices.replaceSubrange(rebuildFrom..., with: newTailSlices)
                    cachedFlattenedRows.replaceSubrange(keptRowCount..., with: newTailRows)
                    for (delta, row) in newTailRows.enumerated() where nextIndexById[row.id] == nil {
                        nextIndexById[row.id] = keptRowCount + delta
                    }
                    cachedRowIndexById = nextIndexById
                    rowsVersion &+= 1
                    return true
                }
            }
        }

        // Fast O(K) incremental head-prepend path: when older turns are prepended onto an unchanged
        // suffix (`lastFlattenedTurns[0]` or `[1]` aligns at `shift > 0`), only flatten the newly
        // prepended prefix + boundary turn and reuse `cachedTurnSlices[keepFrom...]` directly on
        // `@MainActor` instead of re-flattening and deep-comparing all `0..<N` turns.
        if let prevOpts = lastFlattenedOptions,
           prevOpts.matchesGlobalFields(of: options),
           !lastFlattenedTurns.isEmpty,
           cachedTurnSlices.count == lastFlattenedTurns.count,
           turns.count > lastFlattenedTurns.count {
            let oldFirstKey = lastFlattenedTurns[0].key
            let oldSecondKey = lastFlattenedTurns.count > 1 ? lastFlattenedTurns[1].key : nil
            let prependAlignment: (prefixEndTurn: Int, keptOldStart: Int)? = {
                if let idx = turns.firstIndex(where: { $0.key == oldFirstKey }), idx > 0 {
                    let oldSuffixCount = lastFlattenedTurns.count - 1
                    if idx + 1 + oldSuffixCount == turns.count
                        && (oldSecondKey == nil || turns[idx + 1].key == oldSecondKey) {
                        return (idx + 1, 1)
                    }
                }
                if let secondKey = oldSecondKey,
                   let sIdx = turns.firstIndex(where: { $0.key == secondKey }), sIdx >= 2 {
                    let oldSuffixCount = lastFlattenedTurns.count - 1
                    if sIdx + oldSuffixCount == turns.count {
                        return (sIdx, 1)
                    }
                }
                return nil
            }()

            if let (prefixEndTurn, keptOldStart) = prependAlignment,
               keptOldStart < cachedTurnSlices.count,
               prefixEndTurn <= turns.count {
                let tailUnchanged = lastFlattenedTurns.last?.key == turns.last?.key
                    && prevOpts == options
                    && lastFlattenedTurns[keptOldStart...].elementsEqual(
                        turns[prefixEndTurn...],
                        by: { $0.key == $1.key && $0.anchorSeq == $1.anchorSeq }
                    )
                if tailUnchanged {
                    let nextFirstStepKey = OrbitStageRowBuilder.firstStepBearingTurnKey(
                        in: turns,
                        isPersonalAgentSession: options.isPersonalAgentSession
                    )
                    let prefixTurns = Array(turns[..<prefixEndTurn])
                    let newPrefixSlices = OrbitStageRowBuilder.flattenTurnRange(
                        turns: prefixTurns,
                        fromTurnIndex: 0,
                        isLatestTurnActive: false,
                        activeTurnKey: options.activeTurnKey,
                        agentStatusLabel: nil,
                        hasLiveBackgroundTasks: false,
                        stepDisplayMode: options.stepDisplayMode,
                        isPersonalAgentSession: options.isPersonalAgentSession,
                        firstStepBearingTurnKeyOverride: nextFirstStepKey,
                        hasFirstStepBearingOverride: true
                    )
                    var nextSlices: [[StageDisplayRow]] = []
                    nextSlices.reserveCapacity(newPrefixSlices.count + (cachedTurnSlices.count - keptOldStart))
                    nextSlices.append(contentsOf: newPrefixSlices)
                    nextSlices.append(contentsOf: cachedTurnSlices[keptOldStart...])

                    let totalRows = nextSlices.reduce(0) { $0 + $1.count }
                    var nextRows: [StageDisplayRow] = []
                    nextRows.reserveCapacity(totalRows)
                    for slice in nextSlices {
                        nextRows.append(contentsOf: slice)
                    }

                    lastFlattenedTurns = turns
                    lastFlattenedOptions = options
                    cachedTurnSlices = nextSlices
                    cachedFirstStepBearingTurnKey = nextFirstStepKey
                    if emitWillChange {
                        objectWillChange.send()
                    }
                    cachedFlattenedRows = nextRows
                    cachedRowIndexById = Self.buildRowIndexById(nextRows)
                    rowsVersion &+= 1
                    return true
                }
            }
        }

        let (nextSlices, nextRows, firstStepKey) = Self.flattenAllSlices(turns: turns, options: options)
        lastFlattenedTurns = turns
        lastFlattenedOptions = options
        cachedTurnSlices = nextSlices
        cachedFirstStepBearingTurnKey = firstStepKey
        guard nextRows != cachedFlattenedRows else { return false }
        if emitWillChange {
            objectWillChange.send()
        }
        cachedFlattenedRows = nextRows
        cachedRowIndexById = Self.buildRowIndexById(nextRows)
        rowsVersion &+= 1
        return true
    }

    private static func flattenAllSlices(
        turns: [FfiStageTurn],
        options: ProjectionOptions
    ) -> (slices: [[StageDisplayRow]], rows: [StageDisplayRow], firstStepBearingTurnKey: String?) {
        let firstStepKey = OrbitStageRowBuilder.firstStepBearingTurnKey(
            in: turns,
            isPersonalAgentSession: options.isPersonalAgentSession
        )
        let slices = OrbitStageRowBuilder.flattenTurnRange(
            turns: turns,
            fromTurnIndex: 0,
            isLatestTurnActive: options.isLatestTurnActive,
            activeTurnKey: options.activeTurnKey,
            agentStatusLabel: options.agentStatusLabel,
            hasLiveBackgroundTasks: options.hasLiveBackgroundTasks,
            stepDisplayMode: options.stepDisplayMode,
            isPersonalAgentSession: options.isPersonalAgentSession,
            firstStepBearingTurnKeyOverride: firstStepKey,
            hasFirstStepBearingOverride: true
        )
        var rows: [StageDisplayRow] = []
        rows.reserveCapacity(slices.reduce(0) { $0 + $1.count })
        for slice in slices {
            rows.append(contentsOf: slice)
        }
        return (slices, rows, firstStepKey)
    }

    private static func buildRowIndexById(_ rows: [StageDisplayRow]) -> [String: Int] {
        var indexById: [String: Int] = [:]
        indexById.reserveCapacity(rows.count)
        for (offset, row) in rows.enumerated() where indexById[row.id] == nil {
            indexById[row.id] = offset
        }
        return indexById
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

    internal func applyAgentStageAndProjection(
        _ next: FfiAgentStage?,
        force: Bool = false,
        replaceFromTurnIndex: Int? = nil,
        isLatestTurnActive: Bool,
        activeTurnKey nextActiveTurnKey: String?,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool,
        stepDisplayMode: OrbitStepDisplayMode,
        isPersonalAgentSession: Bool
    ) {
        if activeTurnKey != nextActiveTurnKey {
            activeTurnKey = nextActiveTurnKey
        }
        pendingIncrementalReplaceFromTurnIndex = replaceFromTurnIndex
        let options = ProjectionOptions(
            isLatestTurnActive: isLatestTurnActive,
            activeTurnKey: nextActiveTurnKey,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgentSession: isPersonalAgentSession
        )
        projectionOptions = options
        let didMutateStage = setAgentStage(next, force: force)
        if !didMutateStage && lastFlattenedOptions != options {
            pendingIncrementalReplaceFromTurnIndex = nil
            updateCachedFlattenedRows(
                isLatestTurnActive: isLatestTurnActive,
                activeTurnKey: nextActiveTurnKey,
                agentStatusLabel: agentStatusLabel,
                hasLiveBackgroundTasks: hasLiveBackgroundTasks,
                stepDisplayMode: stepDisplayMode,
                isPersonalAgentSession: isPersonalAgentSession
            )
        }
    }

    @discardableResult
    func setAgentStage(_ next: FfiAgentStage?, force: Bool = false) -> Bool {
        switch (agentStage, next) {
        case (nil, nil):
            return false
        case let (lhs?, rhs?):
            let sameSession = lhs.hostId == rhs.hostId
                && lhs.agent?.agentId == rhs.agent?.agentId
            if !sameSession {
                resetPaginationMetadata()
            }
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
            agentStage = rhs
            syncDerivedPaginationMetadata(from: rhs)
            return true
        case (_, nil):
            agentStage = nil
            resetPaginationMetadata()
            return true
        case (nil, let rhs?):
            resetPaginationMetadata()
            agentStage = rhs
            syncDerivedPaginationMetadata(from: rhs)
            return true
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

        if !delta.tailChangedTurns.isEmpty {
            let tailFrom = Int(delta.tailReplaceFromTurnIndex)
            guard tailFrom <= mergedTurns.count else { return .fallbackRequired }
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
        let nextPlanApproval = mustApplyAux ? delta.pendingPlanApproval : current.pendingPlanApproval
        if mustApplyAux {
            if auxRevision != delta.auxRevision {
                auxRevision = delta.auxRevision
            }
            if pendingPlanApproval != delta.pendingPlanApproval {
                pendingPlanApproval = delta.pendingPlanApproval
            }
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
            latestSeq: max(delta.latestSeq, current.latestSeq),
            pendingPlanApproval: nextPlanApproval
        )

        if windowStartTurnIndex != delta.windowStartTurnIndex {
            windowStartTurnIndex = delta.windowStartTurnIndex
        }
        var nextOldestSeq = oldestLoadedSeq
        if delta.oldestLoadedSeq > 0 {
            nextOldestSeq = delta.oldestLoadedSeq
        } else if let first = mergedTurns.first {
            let derived = Self.earliestSeq(in: first)
            if derived > 0 { nextOldestSeq = derived }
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

        let nextFirstKey = mergedTurns.first?.key ?? ""
        let headKeyChanged = !nextFirstKey.isEmpty && nextFirstKey != prevFirstKey
        let netAddedTurns = max(0, mergedTurns.count - prevTurnCount)
        let oldestSeqAdvanced = prevOldestSeq > 0 && oldestLoadedSeq > 0 && oldestLoadedSeq < prevOldestSeq

        agentStage = nextStage

        let effectiveOlder = delta.hasOlderHistory || delta.hasOlderTurns || delta.windowStartTurnIndex > 0 || outlineProvesOlder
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
        localPageSize: UInt32 = 20,
        remoteEventStep: UInt32 = 200,
        managedLoadingGeneration: UInt64? = nil
    ) async -> OrbitOlderStageLoadResult {
        guard (managedLoadingGeneration != nil || !stageState.isLoadingOlderTurns),
              stageState.effectiveHasOlderHistory,
              let hostId = selectedHostId,
              let agentId = selectedAgentId,
              let scope = captureHostScope(hostId: hostId),
              let coreRef = self.core,
              let stage = stageState.agentStage,
              !stage.turns.isEmpty else {
            return .skipped
        }

        let selectionGeneration = stageSelectionGeneration
        func scopeIsCurrent() -> Bool {
            !Task.isCancelled && isScopeCurrent(scope) && selectedAgentId == agentId
                && stageSelectionGeneration == selectionGeneration
        }
        let ownsLoadingIndicator = managedLoadingGeneration == nil
        let loadGeneration = managedLoadingGeneration ?? stageState.beginLoadingOlderTurns()
        var handedOffToFallback = false
        var appliedIncrementalPrepend = false
        defer {
            if ownsLoadingIndicator && !handedOffToFallback {
                stageState.endLoadingOlderTurns(generation: loadGeneration)
            }
            if !handedOffToFallback && !appliedIncrementalPrepend,
               isScopeCurrent(scope),
               selectedAgentId == agentId,
               stageSelectionGeneration == selectionGeneration {
                scheduleStageReloadAfterPrepend(hostId: hostId, agentId: agentId)
            }
        }

        // Path 1: Local cached turn window slice (`windowStartTurnIndex > 0`) — zero network roundtrip.
        if stageState.windowStartTurnIndex > 0 {
            let currentWindowStart = stageState.windowStartTurnIndex
            let currentAuxRevision = stageState.auxRevision
            let start = currentWindowStart > localPageSize ? (currentWindowStart - localPageSize) : 0
            let count = currentWindowStart - start
            if count > 0 {
                let slice = await fetchStageTurnsSlice(
                    hostId: hostId,
                    agentId: agentId,
                    startTurnIndex: start,
                    count: count
                )
                guard scopeIsCurrent() else {
                    return .skipped
                }
                guard stageState.windowStartTurnIndex == currentWindowStart,
                      stageState.agentStage?.revision == stage.revision,
                      stageState.auxRevision == currentAuxRevision,
                      slice.count == Int(count) else {
                    return .noProgress(hasOlderHistory: stageState.effectiveHasOlderHistory)
                }
                let prevFirstKey = stage.turns.first?.key ?? ""
                let card = activeAgent ?? stage.agent
                let running = card?.isForegroundRunning == true
                stageState.prepareProjectionOptions(
                    isLatestTurnActive: running,
                    activeTurnKey: stageState.activeTurnKey,
                    agentStatusLabel: running ? card?.statusLabel : nil,
                    hasLiveBackgroundTasks: running && stage.insights.backgroundTasks.contains(where: { $0.status == .running }),
                    stepDisplayMode: stepDisplayMode,
                    isPersonalAgentSession: selectedAgentId != nil && card?.isPersonalRouter == true
                )
                let added = stageState.applyPrependedTurnSlice(slice, newWindowStart: start, hostId: hostId)
                guard added > 0 else { return .noProgress(hasOlderHistory: stageState.effectiveHasOlderHistory) }
                appliedIncrementalPrepend = true
                refreshStageProjection()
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

        func probeHistory(allowFallback: Bool) async -> OrbitOlderStageLoadResult? {
            guard scopeIsCurrent(), let current = stageState.agentStage else { return .skipped }
            let window = stageState.windowStartTurnIndex
            let request = buildPrependRequest(from: current)
            let oldest = stageState.effectiveOldestLoadedSeq
            guard let delta = await fetchStagePrependDelta(request) else { return nil }
            guard scopeIsCurrent() else { return .skipped }
            guard stageState.agentStage?.revision == request.sinceRevision,
                  stageState.windowStartTurnIndex == window,
                  (stageState.auxRevision > 0 ? stageState.auxRevision : nil) == request.sinceAuxRevision else {
                return nil
            }
            let progressed = !delta.prependedTurns.isEmpty
                || (oldest > 0 && delta.oldestLoadedSeq > 0 && delta.oldestLoadedSeq < oldest)
            let reachedEnd = !delta.hasOlderHistory && !delta.hasOlderTurns && !stageState.outlineProvesOlder
            if delta.fallbackFull {
                guard allowFallback else { return nil }
                handedOffToFallback = true
                stageState.handOffOlderTurnsLoadingToFallback(generation: loadGeneration)
                reloadExpandedStageWindow(hostId: hostId, agentId: agentId, additionalTurns: localPageSize)
                return .fallbackDispatched
            }
            guard progressed || reachedEnd else { return nil }
            let mustApplyAux = !delta.auxUnchanged || delta.auxRevision != stageState.auxRevision
            let nextInsights = mustApplyAux ? delta.insights : current.insights
            let projectionCard = activeAgent ?? delta.agent ?? current.agent
            let projectedNonEmpty = !current.turns.isEmpty || !delta.prependedTurns.isEmpty || !delta.tailChangedTurns.isEmpty
            let projectedRunning = projectionCard?.isForegroundRunning == true && projectedNonEmpty
            stageState.prepareProjectionOptions(
                isLatestTurnActive: projectedRunning,
                activeTurnKey: delta.activeTurnKey,
                agentStatusLabel: projectedRunning ? projectionCard?.statusLabel : nil,
                hasLiveBackgroundTasks: projectedRunning && nextInsights.backgroundTasks.contains(where: { $0.status == .running }),
                stepDisplayMode: stepDisplayMode,
                isPersonalAgentSession: selectedAgentId != nil && projectionCard?.isPersonalRouter == true
            )
            switch stageState.applyPrependDelta(delta, hostId: hostId) {
            case let .applied(added, headChanged, seqAdvanced, hasOlder):
                appliedIncrementalPrepend = true
                refreshStageProjection()
                updateActivePendingDecisions()
                syncLiveActivityFromFleetState(stageAgent: delta.agent)
                if added > 0 || headChanged || seqAdvanced {
                    return .prepended(turnsAdded: added, headKeyChanged: headChanged,
                                      oldestSeqAdvanced: seqAdvanced, hasOlderHistory: hasOlder)
                }
                return hasOlder ? .noProgress(hasOlderHistory: true) : .noMoreHistory
            case .fallbackRequired:
                handedOffToFallback = true
                stageState.handOffOlderTurnsLoadingToFallback(generation: loadGeneration)
                reloadExpandedStageWindow(hostId: hostId, agentId: agentId, additionalTurns: localPageSize)
                return .fallbackDispatched
            case .ignored:
                return nil
            }
        }

        guard scopeIsCurrent() else { return .skipped }
        // Install the continuation before dispatch so an immediate replica notification is retained.
        let notifications = stageState.olderHistoryNotifications(hostId: hostId, agentId: agentId)
        let timeout = Task { [weak stageState] in
            do { try await Task.sleep(nanoseconds: 4_800_000_000) } catch { return }
            stageState?.cancelOlderHistoryWait(token: notifications.token)
        }
        defer { timeout.cancel() }
        let dispatchTask = Task.detached(priority: .userInitiated) { () -> Bool in
            guard !Task.isCancelled else { return false }
            return coreRef.loadOlderAgentTimeline(hostId: hostId, agentId: agentId, limitEvents: remoteEventStep)
        }
        let dispatched = await withTaskCancellationHandler {
            await dispatchTask.value
        } onCancel: {
            dispatchTask.cancel()
        }
        guard scopeIsCurrent() else { return .skipped }
        if !dispatched {
            if stageState.effectiveOldestLoadedSeq <= 1 && !stageState.outlineProvesOlder {
                stageState.setHasOlderHistory(false)
                stageState.setStageHasOlderTurns(false)
                return .noMoreHistory
            }
            return .noProgress(hasOlderHistory: stageState.effectiveHasOlderHistory)
        }
        for await _ in notifications.stream {
            if let result = await probeHistory(allowFallback: true) { return result }
        }
        guard scopeIsCurrent() else { return .skipped }
        if let result = await probeHistory(allowFallback: true) { return result }
        return .noProgress(hasOlderHistory: stageState.effectiveHasOlderHistory)
    }
}

/// Isolated high-frequency observable slice for interactive PTY frames and scrollback history.
@MainActor
public final class OrbitTerminalState: ObservableObject {
    @Published public private(set) var terminalScreen: FfiTerminalScreen? = nil
    /// Rolling scrollback keyed by host and terminal identity.
    /// Updated atomically alongside `terminalScreen` to emit at most one `objectWillChange` per PTY frame.
    public private(set) var scrollbackByTerminalId: [String: [String]] = [:]

    private let maxScrollbackLines = 5000
    private var terminalRecency: [String] = []
    private(set) var terminalScreenHostId: String?
    private(set) var terminalScreenTerminalId: String?
    private var screenDelta: (slot: UInt8, terminalId: String?, revision: UInt64)?
    private(set) var screenGeneration: UInt64 = 0

    public init() {}

    private func scrollbackKey(_ terminalId: String, hostId: String?) -> String {
        "\(hostId ?? "")::\(terminalId)"
    }

    public func scrollbackLines(for terminalId: String?, hostId: String? = nil) -> [String] {
        guard let tid = terminalId, !tid.isEmpty else { return [] }
        let key = scrollbackKey(tid, hostId: hostId ?? terminalScreenHostId)
        return scrollbackByTerminalId[key] ?? []
    }

    func clearScrollback(for terminalId: String, hostId: String? = nil) {
        let key = scrollbackKey(terminalId, hostId: hostId ?? terminalScreenHostId)
        terminalRecency.removeAll { $0 == key }
        if scrollbackByTerminalId[key] != nil {
            objectWillChange.send()
            scrollbackByTerminalId.removeValue(forKey: key)
        }
    }

    func purge(hostId: String) {
        let prefix = "\(hostId)::"
        terminalRecency.removeAll { $0.hasPrefix(prefix) }
        let hadScrollback = scrollbackByTerminalId.keys.contains { $0.hasPrefix(prefix) }
        let willClearScreen = terminalScreenHostId == hostId
        if hadScrollback {
            if !willClearScreen {
                objectWillChange.send()
            }
            scrollbackByTerminalId = scrollbackByTerminalId.filter { !$0.key.hasPrefix(prefix) }
        }
        if willClearScreen { setTerminalScreen(nil) }
    }

    func deltaRevision(hostId: String, slot: UInt8, terminalId: String?) -> UInt64 {
        guard terminalScreenHostId == hostId, let screenDelta, screenDelta.slot == slot,
              screenDelta.terminalId == terminalId else { return 0 }
        return screenDelta.revision
    }

    func applyDelta(_ delta: FfiTerminalScreenDelta, hostId: String, terminalId: String?) {
        let revision = deltaRevision(hostId: hostId, slot: delta.slot, terminalId: terminalId)
        guard delta.reset || revision != 0 else { return }
        guard delta.reset || revision != delta.revision else { return }

        let didChangeRows = delta.reset || !delta.changedRows.isEmpty
        let didChangeScrollback = delta.reset || delta.scrollbackLines != nil
        if !didChangeRows, !didChangeScrollback, let current = terminalScreen,
           terminalScreenHostId == hostId, terminalScreenTerminalId == terminalId,
           current.cols == delta.cols, current.rows == delta.rows,
           current.cursorRow == delta.cursorRow, current.cursorCol == delta.cursorCol {
            screenDelta = (delta.slot, terminalId, delta.revision)
            return
        }

        var rows = delta.reset ? [] : terminalScreen?.rowsData ?? []
        if delta.reset {
            rows = delta.changedRows.sorted { $0.rowIndex < $1.rowIndex }
        } else {
            for row in delta.changedRows {
                let index = Int(row.rowIndex)
                if rows.indices.contains(index) { rows[index] = row }
            }
        }
        let scrollback = delta.scrollbackLines ?? (delta.reset ? [] : terminalScreen?.scrollbackLines ?? [])
        let screen = FfiTerminalScreen(
            cols: delta.cols, rows: delta.rows, cursorRow: delta.cursorRow, cursorCol: delta.cursorCol,
            rowsData: rows, scrollbackLines: scrollback
        )
        setTerminalScreen(
            screen,
            terminalId: terminalId,
            hostId: hostId,
            coreScrollback: scrollback,
            skipScrollbackIngest: !didChangeRows && !didChangeScrollback,
            knownScreenChanged: true
        )
        screenDelta = (delta.slot, terminalId, delta.revision)
    }

    func setTerminalScreen(
        _ next: FfiTerminalScreen?,
        terminalId: String? = nil,
        hostId: String? = nil,
        coreScrollback: [String]? = nil,
        skipScrollbackIngest: Bool = false,
        knownScreenChanged: Bool = false
    ) {
        screenGeneration &+= 1
        screenDelta = nil
        let nextHostId = next == nil ? nil : hostId
        let nextTerminalId = next == nil ? nil : terminalId
        let identityChanged = terminalScreenHostId != nextHostId || terminalScreenTerminalId != nextTerminalId
        let screenChanged = knownScreenChanged || terminalScreen != next

        var evictKey: String? = nil
        var updatedScrollback: (key: String, lines: [String])? = nil
        if let screen = next, let tid = terminalId, !tid.isEmpty {
            let key = scrollbackKey(tid, hostId: hostId)
            terminalRecency.removeAll { $0 == key }
            terminalRecency.append(key)
            if terminalRecency.count > 8 {
                let candidate = terminalRecency.removeFirst()
                if scrollbackByTerminalId[candidate] != nil {
                    evictKey = candidate
                }
            }
            if !skipScrollbackIngest {
                if let coreScrollback {
                    if let combined = computeCoreScrollback(coreScrollback, screen: screen, terminalId: key) {
                        updatedScrollback = (key, combined)
                    }
                } else if let merged = computeMergedScrollback(screen, terminalId: key) {
                    updatedScrollback = (key, merged)
                }
            }
        }

        if !screenChanged && (identityChanged || evictKey != nil || updatedScrollback != nil) {
            objectWillChange.send()
        }
        terminalScreenHostId = nextHostId
        terminalScreenTerminalId = nextTerminalId
        if let evictKey {
            scrollbackByTerminalId.removeValue(forKey: evictKey)
        }
        if let updatedScrollback {
            scrollbackByTerminalId[updatedScrollback.key] = updatedScrollback.lines
        }
        if screenChanged {
            terminalScreen = next
        }
    }

    private static func trimTrailingWhitespace(_ line: String) -> String {
        var end = line.endIndex
        while end > line.startIndex {
            let prev = line.index(before: end)
            let ch = line[prev]
            if ch.isWhitespace || ch.isNewline {
                end = prev
            } else {
                break
            }
        }
        return end == line.endIndex ? line : String(line[..<end])
    }

    private static func extractVisibleLines(from screen: FfiTerminalScreen) -> [String] {
        var visibleLines: [String] = []
        visibleLines.reserveCapacity(screen.rowsData.count)
        for row in screen.rowsData {
            if row.spans.isEmpty {
                visibleLines.append("")
                continue
            }
            if row.spans.count == 1 {
                visibleLines.append(trimTrailingWhitespace(row.spans[0].text))
                continue
            }
            var raw = ""
            for span in row.spans {
                raw.append(span.text)
            }
            visibleLines.append(trimTrailingWhitespace(raw))
        }
        while let last = visibleLines.last, last.isEmpty {
            visibleLines.removeLast()
        }
        return visibleLines
    }

    private func computeCoreScrollback(_ coreScrollback: [String], screen: FfiTerminalScreen, terminalId tid: String) -> [String]? {
        let visibleLines = Self.extractVisibleLines(from: screen)
        let total = coreScrollback.count + visibleLines.count
        var combined: [String] = []
        if total > maxScrollbackLines {
            let dropCount = total - maxScrollbackLines
            combined.reserveCapacity(maxScrollbackLines)
            if dropCount < coreScrollback.count {
                combined.append(contentsOf: coreScrollback[dropCount...])
                combined.append(contentsOf: visibleLines)
            } else {
                combined.append(contentsOf: visibleLines.suffix(maxScrollbackLines))
            }
        } else {
            combined.reserveCapacity(total)
            combined.append(contentsOf: coreScrollback)
            combined.append(contentsOf: visibleLines)
        }
        return scrollbackByTerminalId[tid] == combined ? nil : combined
    }

    /// Extract visible screen lines (trimmed trailing whitespace) and append any scrolled-off prefix
    /// or novel tail lines to a bounded ring buffer so users can scroll back and copy full history.
    private func computeMergedScrollback(_ screen: FfiTerminalScreen, terminalId tid: String) -> [String]? {
        guard !tid.isEmpty, !screen.rowsData.isEmpty else { return nil }
        let visibleLines = Self.extractVisibleLines(from: screen)
        guard !visibleLines.isEmpty else { return nil }

        let prior = scrollbackByTerminalId[tid] ?? []
        let updated = OrbitTerminalScrollbackLogic.merge(
            history: prior,
            visibleLines: visibleLines,
            windowRows: Int(screen.rows),
            maxLines: maxScrollbackLines
        )
        return scrollbackByTerminalId[tid] == updated ? nil : updated
    }
}
