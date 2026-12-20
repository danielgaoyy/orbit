import Foundation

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
        let dispatched = await OrbitCoreExecutor.shared.runCancellable(lane: .userInitiated) {
            coreRef.loadOlderAgentTimeline(hostId: hostId, agentId: agentId, limitEvents: remoteEventStep)
        } ?? false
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
