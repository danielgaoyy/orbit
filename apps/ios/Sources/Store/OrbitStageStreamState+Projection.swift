import Combine
import Foundation
import SwiftUI

/// Property wrapper for `OrbitStageStreamState` fields that preserves full Combine `$property`
/// publisher compatibility (`AnyPublisher<Value, Never>`) while coalescing `objectWillChange.send()`
/// and deferring Combine emissions across `OrbitStageStreamState.performBatchedMutation(_:)`.
@propertyWrapper
public final class OrbitBatchedPublished<Value> {
    private let subject: CurrentValueSubject<Value, Never>
    private var storage: Value
    private let equals: ((Value, Value) -> Bool)?
    private let onDidSet: (@MainActor (OrbitStageStreamState, Value, Value) -> Void)?
    private var hasPendingBatchEmit = false

    public init(
        wrappedValue: Value,
        onDidSet: (@MainActor (OrbitStageStreamState, Value, Value) -> Void)? = nil
    ) {
        self.storage = wrappedValue
        self.subject = CurrentValueSubject(wrappedValue)
        self.equals = nil
        self.onDidSet = onDidSet
    }

    public init(
        wrappedValue: Value,
        skipDuplicateCheck: Bool = false,
        onDidSet: (@MainActor (OrbitStageStreamState, Value, Value) -> Void)? = nil
    ) where Value: Equatable {
        self.storage = wrappedValue
        self.subject = CurrentValueSubject(wrappedValue)
        self.equals = skipDuplicateCheck ? nil : { $0 == $1 }
        self.onDidSet = onDidSet
    }

    @available(*, unavailable, message: "@OrbitBatchedPublished can only be applied to OrbitStageStreamState properties")
    public var wrappedValue: Value {
        get { fatalError("Accessed OrbitBatchedPublished.wrappedValue directly") }
        set { fatalError("Mutated OrbitBatchedPublished.wrappedValue directly") }
    }

    public var projectedValue: AnyPublisher<Value, Never> {
        subject.eraseToAnyPublisher()
    }

    @MainActor
    public static subscript(
        _enclosingInstance instance: OrbitStageStreamState,
        wrapped wrappedKeyPath: ReferenceWritableKeyPath<OrbitStageStreamState, Value>,
        storage storageKeyPath: ReferenceWritableKeyPath<OrbitStageStreamState, OrbitBatchedPublished<Value>>
    ) -> Value {
        get {
            instance[keyPath: storageKeyPath].storage
        }
        set {
            let wrapper = instance[keyPath: storageKeyPath]
            let oldValue = wrapper.storage
            if let equals = wrapper.equals, equals(oldValue, newValue) {
                return
            }
            instance.emitWillChangeIfNeeded()
            wrapper.storage = newValue
            wrapper.onDidSet?(instance, oldValue, newValue)
            if !wrapper.hasPendingBatchEmit {
                wrapper.hasPendingBatchEmit = true
                instance.enqueueOrEmitBatchSubject {
                    wrapper.hasPendingBatchEmit = false
                    wrapper.subject.send(wrapper.storage)
                }
            }
        }
    }
}

// MARK: - Incremental Stage Flattening & Coarse Sub-Projection Versioning

extension OrbitStageStreamState {

    func syncCoarseSubProjectionVersions() {
        let stage = agentStage
        let hostId = stage?.hostId
        let agent = stage?.agent
        let agentId = agent?.agentId
        let effectivePlanApproval = pendingPlanApproval ?? stage?.pendingPlanApproval
        let lastTurn = stage?.turns.last

        let decisionSnap = DecisionDockSnapshot(
            hostId: hostId,
            agentId: agentId,
            pendingPermissions: stage?.pendingPermissions ?? [],
            pendingQuestions: stage?.pendingQuestions ?? [],
            pendingPlanApproval: effectivePlanApproval,
            isAwaitingPermission: agent?.isAwaitingPermission ?? false
        )
        if lastDecisionDockSnapshot != decisionSnap {
            lastDecisionDockSnapshot = decisionSnap
            decisionDockVersion &+= 1
        }

        let planSnap = PlanShelfSnapshot(
            hostId: hostId,
            agentId: agentId,
            planSteps: stage?.insights.planSteps ?? [],
            latestTurnAnchorSeq: lastTurn?.anchorSeq,
            isForegroundRunning: agent?.isForegroundRunning ?? false,
            isAwaitingPermission: agent?.isAwaitingPermission ?? false
        )
        if lastPlanShelfSnapshot != planSnap {
            lastPlanShelfSnapshot = planSnap
            planShelfVersion &+= 1
        }

        let activitySnap = ActivityWaveSnapshot(
            hostId: hostId,
            agentId: agentId,
            isForegroundRunning: agent?.isForegroundRunning ?? false,
            isBackgroundWaiting: agent?.isBackgroundWaiting ?? false,
            activityState: agent?.activityState,
            foregroundPhase: agent?.foregroundPhase,
            statusLabel: agent?.statusLabel,
            hasRunningSubagents: agent?.hasRunningSubagents ?? false,
            hasPendingAsyncWork: agent?.hasPendingAsyncWork ?? false,
            waitingOn: agent?.waitingOn,
            subagents: stage?.insights.subagents ?? [],
            backgroundTasks: stage?.insights.backgroundTasks ?? [],
            latestTurnHasActiveItem: lastTurn?.hasActiveItem ?? false,
            latestTurnLiveLabel: lastTurn?.workSummaryLiveLabel,
            latestTurnLiveDetail: lastTurn?.workSummaryLiveDetail
        )
        if lastActivityWaveSnapshot != activitySnap {
            lastActivityWaveSnapshot = activitySnap
            activityWaveVersion &+= 1
        }

        let overviewSnap = OverviewSummarySnapshot(
            hostId: hostId,
            agentId: agentId,
            touchedFiles: stage?.insights.touchedFiles ?? [],
            backgroundTasks: stage?.insights.backgroundTasks ?? [],
            subagents: stage?.insights.subagents ?? [],
            detectedLocalUrls: stage?.insights.detectedLocalUrls ?? [],
            planSteps: stage?.insights.planSteps ?? [],
            sessionTurnDiffsCount: stage?.sessionTurnDiffs.count ?? 0,
            pendingPermissionsCount: stage?.pendingPermissions.count ?? 0,
            pendingQuestionsCount: stage?.pendingQuestions.count ?? 0,
            hasPendingPlanApproval: effectivePlanApproval != nil,
            statusLabel: agent?.statusLabel,
            isForegroundRunning: agent?.isForegroundRunning ?? false
        )
        if lastOverviewSummarySnapshot != overviewSnap {
            lastOverviewSummarySnapshot = overviewSnap
            overviewSummaryVersion &+= 1
        }
    }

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
        pendingPrependTailChangedTurnKeys = []
        emitWillChangeIfNeeded()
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
            pendingPrependTailChangedTurnKeys = []
            if !cachedFlattenedRows.isEmpty {
                emitWillChangeIfNeeded()
                cachedFlattenedRows = []
                cachedRowIndexById = [:]
                rowsVersion &+= 1
            }
            return
        }
        _ = applyIncrementalOrFullFlatten(turns: turns, options: options, replaceHint: nil, emitWillChange: true)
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
        performBatchedMutation {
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
    }

    func rebuildCachedFlattenedRows() {
        let options = projectionOptions
        let turns = agentStage?.turns ?? []
        let hint = pendingIncrementalReplaceFromTurnIndex
        pendingIncrementalReplaceFromTurnIndex = nil
        if turns.isEmpty {
            lastFlattenedTurns = []
            lastFlattenedOptions = options
            cachedTurnSlices = []
            cachedFirstStepBearingTurnKey = nil
            pendingPrependTailChangedTurnKeys = []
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
            pendingPrependTailChangedTurnKeys = []
            return
        }
        _ = applyIncrementalOrFullFlatten(turns: turns, options: options, replaceHint: hint, emitWillChange: false)
    }

    /// Re-flattens only mutated tail turns when the leading turn prefix & global projection options
    /// are unchanged, or reuses verified middle slices on head-prepends when `firstStepBearingTurnKey`
    /// is unchanged, falling back to full slice rebuild on session switches / mode changes.
    func applyIncrementalOrFullFlatten(
        turns: [FfiStageTurn],
        options: ProjectionOptions,
        replaceHint: Int?,
        emitWillChange: Bool
    ) -> Bool {
        let tailChangedTurnKeys = pendingPrependTailChangedTurnKeys
        pendingPrependTailChangedTurnKeys = []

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
                        emitWillChangeIfNeeded()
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
        // suffix (`lastFlattenedTurns[0]` or `[1]` aligns at `shift > 0`), verify BOTH full turn
        // equality (excluding `tailChangedTurnKeys` from slice reuse) AND `nextFirstStepKey == cachedFirstStepBearingTurnKey`
        // before reusing `cachedTurnSlices` on `@MainActor`.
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
               prefixEndTurn < turns.count {
                let nextFirstStepKey = OrbitStageRowBuilder.firstStepBearingTurnKey(
                    in: turns,
                    isPersonalAgentSession: options.isPersonalAgentSession
                )
                if nextFirstStepKey == cachedFirstStepBearingTurnKey {
                    let suffixLen = turns.count - prefixEndTurn
                    var reusableCount = 0
                    while reusableCount < suffixLen {
                        let oldTurn = lastFlattenedTurns[keptOldStart + reusableCount]
                        let newTurn = turns[prefixEndTurn + reusableCount]
                        let isLastTurn = (prefixEndTurn + reusableCount) == (turns.count - 1)
                        if tailChangedTurnKeys.contains(newTurn.key)
                            || oldTurn != newTurn
                            || (isLastTurn && prevOpts != options) {
                            break
                        }
                        reusableCount += 1
                    }

                    if reusableCount > 0 {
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
                        let reusedOldRange = keptOldStart..<(keptOldStart + reusableCount)
                        let tailRebuildFrom = prefixEndTurn + reusableCount

                        var nextSlices: [[StageDisplayRow]] = []
                        nextSlices.reserveCapacity(turns.count)
                        nextSlices.append(contentsOf: newPrefixSlices)
                        nextSlices.append(contentsOf: cachedTurnSlices[reusedOldRange])

                        if tailRebuildFrom < turns.count {
                            var existingIds: Set<String> = []
                            existingIds.reserveCapacity(nextSlices.reduce(0) { $0 + $1.count })
                            for slice in nextSlices {
                                for row in slice { existingIds.insert(row.id) }
                            }
                            let newTailSlices = OrbitStageRowBuilder.flattenTurnRange(
                                turns: turns,
                                fromTurnIndex: tailRebuildFrom,
                                isLatestTurnActive: options.isLatestTurnActive,
                                activeTurnKey: options.activeTurnKey,
                                agentStatusLabel: options.agentStatusLabel,
                                hasLiveBackgroundTasks: options.hasLiveBackgroundTasks,
                                stepDisplayMode: options.stepDisplayMode,
                                isPersonalAgentSession: options.isPersonalAgentSession,
                                firstStepBearingTurnKeyOverride: nextFirstStepKey,
                                hasFirstStepBearingOverride: true,
                                hasPriorRows: !existingIds.isEmpty,
                                existingIdLookup: { existingIds.contains($0) }
                            )
                            nextSlices.append(contentsOf: newTailSlices)
                        }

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
                            emitWillChangeIfNeeded()
                        }
                        cachedFlattenedRows = nextRows
                        cachedRowIndexById = Self.buildRowIndexById(nextRows)
                        rowsVersion &+= 1
                        return true
                    }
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
            emitWillChangeIfNeeded()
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
}
