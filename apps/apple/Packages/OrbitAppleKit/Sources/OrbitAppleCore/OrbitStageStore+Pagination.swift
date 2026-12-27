import Foundation
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Older-History Pagination & Sequence Deep-Link Loading

extension OrbitStageStore {
    private static let remotePrependBackoffMs: [UInt64] = [25, 50, 80, 120]
    private static let remotePrependMaxWaitMs: UInt64 = 6_000

    /// Applies an incremental older-history `FfiAgentStagePrependDelta`, matching Rust SSOT
    /// post-head-replace indexing (`replaceHeadCount`, then `tailReplaceFromTurnIndex`).
    /// When `omitSessionDiffs` is `true` and `!delta.auxUnchanged` with omitted diffs, keeps
    /// `self.auxRevision` at its prior value so the next `refreshDelta` fetches authoritative
    /// `sessionTurnDiffs` instead of freezing stale diffs.
    /// Returns `false` if the Rust core requested `fallbackFull` or bounds drift requires full pull.
    @discardableResult
    public func applyPrependDelta(
        _ delta: FfiAgentStagePrependDelta,
        omitSessionDiffs: Bool = true
    ) -> Bool {
        guard !delta.fallbackFull, let existingMeta = stageMetadataStage else {
            return false
        }
        guard delta.hostId == scope.hostId,
              delta.agent.map({ $0.agentId == scope.agentId }) ?? true else {
            return true
        }
        guard delta.revision >= existingMeta.revision else {
            return true
        }

        let prevTurnCount = turns.count
        let replaceHeadCount = Int(delta.replaceHeadCount)
        guard replaceHeadCount <= prevTurnCount else {
            return false
        }
        let projectedCountAfterHead = prevTurnCount - replaceHeadCount + delta.prependedTurns.count
        if !delta.tailChangedTurns.isEmpty {
            let tailFrom = Int(delta.tailReplaceFromTurnIndex)
            guard tailFrom <= projectedCountAfterHead else {
                return false
            }
        }

        let turnsMutated = !delta.prependedTurns.isEmpty || replaceHeadCount > 0 || !delta.tailChangedTurns.isEmpty
        if turnsMutated {
            if replaceHeadCount > 0 || !delta.prependedTurns.isEmpty {
                turns.replaceSubrange(0..<replaceHeadCount, with: delta.prependedTurns)
            }
            if !delta.tailChangedTurns.isEmpty {
                let tailFrom = Int(delta.tailReplaceFromTurnIndex)
                turns.replaceSubrange(tailFrom..<turns.count, with: delta.tailChangedTurns)
            }
            indexMaps.applyPrependedOrReplaced(
                mutatedTurns: delta.prependedTurns + delta.tailChangedTurns,
                mergedTurns: turns,
                keyOf: \.key,
                needsLiveSubagents: Self.computeTurnNeedsLiveSubagents,
                hasInlineAgentEmbed: Self.computeTurnHasInlineAgentEmbed,
                outlineSignature: Self.outlineSignature
            )
            syncIndexVersions()
            reconcileTurnSlotsFull()
        }

        let auxRes = OrbitStageStoreReducer.resolvePrependAux(
            currentAuxRevision: auxRevision,
            deltaAuxRevision: delta.auxRevision,
            auxUnchanged: delta.auxUnchanged,
            omitSessionDiffs: omitSessionDiffs,
            incomingDiffsEmpty: delta.sessionTurnDiffs.isEmpty
        )
        let permissions = auxRes.reuseAux ? existingMeta.pendingPermissions : delta.pendingPermissions
        let questions = auxRes.reuseAux ? existingMeta.pendingQuestions : delta.pendingQuestions
        let diffs = (auxRes.reuseAux || auxRes.diffsWereOmitted) ? existingMeta.sessionTurnDiffs : delta.sessionTurnDiffs
        let nextInsights = auxRes.reuseAux ? existingMeta.insights : delta.insights
        let planApproval = auxRes.reuseAux ? existingMeta.pendingPlanApproval : delta.pendingPlanApproval

        let addedCount = max(0, turns.count - prevTurnCount)
        let resolvedAgent = delta.agent ?? existingMeta.agent
        let nextLatestSeq = max(delta.latestSeq, existingMeta.latestSeq)
        let agentStructurallyChanged = !Self.agentCardEqualsStructurally(existingMeta.agent, resolvedAgent)
        updateStageMetadata(
            revision: delta.revision,
            hostId: delta.hostId,
            agent: resolvedAgent,
            pendingPermissions: permissions,
            pendingQuestions: questions,
            sessionTurnDiffs: diffs,
            insights: nextInsights,
            latestSeq: nextLatestSeq,
            pendingPlanApproval: planApproval,
            bumpMetadataVersion: existingMeta.hostId != delta.hostId || agentStructurallyChanged || !auxRes.reuseAux
        )

        if !hasLoadedStage {
            hasLoadedStage = true
        }
        let nextHasTurns = !turns.isEmpty
        if hasTurns != nextHasTurns { hasTurns = nextHasTurns }
        if !Self.agentCardEqualsStructurally(agentCard, resolvedAgent) { agentCard = resolvedAgent }
        if latestSeq != nextLatestSeq { latestSeq = nextLatestSeq }
        if revision != delta.revision { revision = delta.revision }
        if !auxRes.reuseAux {
            if auxRes.auxRevisionAdvanced {
                auxRevision = auxRes.nextAuxRevision
            }
            if pendingPermissions != permissions { pendingPermissions = permissions }
            if pendingQuestions != questions { pendingQuestions = questions }
            if !auxRes.diffsWereOmitted {
                if auxRes.auxRevisionAdvanced {
                    if !(sessionTurnDiffs.isEmpty && diffs.isEmpty) {
                        sessionTurnDiffs = diffs
                    }
                } else if sessionTurnDiffs != diffs {
                    sessionTurnDiffs = diffs
                }
            }
            if self.insights != nextInsights { self.insights = nextInsights }
            if pendingPlanApproval != planApproval { pendingPlanApproval = planApproval }
        }
        if windowStartTurnIndex != delta.windowStartTurnIndex { windowStartTurnIndex = delta.windowStartTurnIndex }
        if totalTurnCount != delta.totalTurnCount { totalTurnCount = delta.totalTurnCount }
        if hasOlderTurns != delta.hasOlderTurns { hasOlderTurns = delta.hasOlderTurns }
        if hasOlderHistory != delta.hasOlderHistory { hasOlderHistory = delta.hasOlderHistory }
        let resolvedOldest: UInt64 = {
            if delta.oldestLoadedSeq > 0 { return delta.oldestLoadedSeq }
            if let first = turns.first {
                let derived = Self.earliestSeq(in: first)
                if derived > 0 { return derived }
            }
            return oldestLoadedSeq
        }()
        if oldestLoadedSeq != resolvedOldest { oldestLoadedSeq = resolvedOldest }
        if activeTurnKey != delta.activeTurnKey { activeTurnKey = delta.activeTurnKey }
        if addedCount > 0 {
            hasExpandedWindow = true
            lastPrependAddedTurnCount = addedCount
            prependCommitVersion &+= 1
        }
        return true
    }

    public func resolvedTurnLimit(explicit: UInt32? = nil) -> UInt32? {
        OrbitStageStoreReducer.resolvedTurnLimit(
            explicit: explicit,
            defaultTurnLimit: defaultTurnLimit,
            hasExpandedWindow: hasExpandedWindow,
            loadedTurnCount: turns.count
        )
    }

    /// Loads an older history page.
    /// 1. When `windowStartTurnIndex > 0`, slices the next cached window page directly from Rust
    ///    (`agentStageTurnsSlice`) in O(K) without reloading SQLite or remote daemon history.
    ///    When `targetTurnIndex` is supplied, widens the slice/window cleanly to reach it directly.
    /// 2. When `windowStartTurnIndex == 0 && hasOlderHistory`, requests an older timeline page via
    ///    `loadOlderAgentTimeline` and merges it using the O(K) `agentStagePrependDelta` contract,
    ///    polling with adaptive backoff (`25ms -> 50ms -> 80ms -> 120ms`, up to 6s total) while
    ///    checking `Task.isCancelled` and `scopeGeneration` on every step for high-latency Relay hosts.
    public func loadOlderTurns(
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        pageSize: UInt32 = 24,
        targetTurnIndex: UInt32? = nil,
        lane: OrbitCoreLane = .userInitiated,
        beforeCommit: (@MainActor ([FfiStageTurn]) async -> Void)? = nil
    ) async {
        guard effectiveHasOlderHistory, !isLoadingOlderTurns, let existingMeta = stageMetadataStage else { return }
        prependGeneration &+= 1
        let gen = prependGeneration
        let capturedScopeGen = scopeGeneration
        isLoadingOlderTurns = true
        defer {
            if prependGeneration == gen && isLoadingOlderTurns {
                isLoadingOlderTurns = false
            }
        }

        // Fast Path: Reveal the next cached older turn slice inside Rust's already-loaded timeline.
        let capturedHostId = scope.hostId
        let capturedAgentId = scope.agentId
        if windowStartTurnIndex > 0 {
            let capturedWindowStart = windowStartTurnIndex
            let step = max(1, pageSize)
            let defaultNextStart = capturedWindowStart > step ? (capturedWindowStart - step) : 0
            let nextStart: UInt32
            if let targetTurnIndex, targetTurnIndex < capturedWindowStart {
                nextStart = min(targetTurnIndex, defaultNextStart)
            } else {
                nextStart = defaultNextStart
            }
            let sliceCount = capturedWindowStart - nextStart
            guard let olderSlice: [FfiStageTurn] = await executor.runCancellable(lane: lane, {
                core.agentStageTurnsSlice(
                    hostId: capturedHostId,
                    agentId: capturedAgentId,
                    startTurnIndex: nextStart,
                    count: sliceCount
                )
            }) else {
                return
            }
            guard !Task.isCancelled, prependGeneration == gen, scopeGeneration == capturedScopeGen else { return }
            let expectedFirstKey = turns.first?.key
            let sliceContinuous = olderSlice.count == Int(sliceCount)
                && (expectedFirstKey == nil || olderSlice.last?.key != expectedFirstKey)
            if !olderSlice.isEmpty,
               sliceContinuous,
               windowStartTurnIndex == capturedWindowStart,
               stageMetadataStage != nil {
                if let beforeCommit {
                    await beforeCommit(olderSlice)
                    guard !Task.isCancelled,
                          prependGeneration == gen,
                          scopeGeneration == capturedScopeGen,
                          windowStartTurnIndex == capturedWindowStart,
                          stageMetadataStage != nil else {
                        return
                    }
                }
                if !hasLoadedStage { hasLoadedStage = true }
                turns.insert(contentsOf: olderSlice, at: 0)
                indexMaps.applyPrependedOrReplaced(
                    mutatedTurns: olderSlice,
                    mergedTurns: turns,
                    keyOf: \.key,
                    needsLiveSubagents: Self.computeTurnNeedsLiveSubagents,
                    hasInlineAgentEmbed: Self.computeTurnHasInlineAgentEmbed,
                    outlineSignature: Self.outlineSignature
                )
                syncIndexVersions()
                reconcileTurnSlotsFull()
                if !hasTurns { hasTurns = !turns.isEmpty }
                windowStartTurnIndex = nextStart
                hasOlderTurns = (nextStart > 0) || hasOlderHistory
                if oldestLoadedSeq == 0, let first = turns.first {
                    let derived = Self.earliestSeq(in: first)
                    if derived > 0 {
                        oldestLoadedSeq = derived
                    }
                }
                hasExpandedWindow = true
                lastPrependAddedTurnCount = olderSlice.count
                prependCommitVersion &+= 1
                return
            }
            hasExpandedWindow = true
            let widenedLimit = UInt32(max(Int(defaultTurnLimit ?? 0), turns.count + Int(sliceCount)))
            await refreshDelta(core: core, executor: executor, turnLimit: widenedLimit, forceFull: true, lane: lane)
            return
        }

        // Deep History Path: windowStartTurnIndex == 0 && hasOlderHistory -> fetch older events
        // from SQLite / remote daemon before merging via `agentStagePrependDelta`.
        guard hasOlderHistory else {
            if hasOlderTurns { hasOlderTurns = false }
            return
        }
        hasExpandedWindow = true
        let capturedRevision = revision
        let capturedWindowStart = windowStartTurnIndex
        let capturedAuxRevision = auxRevision
        let capturedPrependVersion = prependCommitVersion
        let capturedOldestSeq = oldestLoadedSeq
        let knownFirstKey = turns.first?.key ?? ""
        let knownSecondKey = turns.count > 1 ? turns[1].key : ""
        let knownTailKey = turns.last?.key ?? ""
        let knownTurnCount = UInt32(turns.count)

        guard let requested = await executor.runCancellable(lane: lane, {
            core.loadOlderAgentTimeline(hostId: capturedHostId, agentId: capturedAgentId, limitEvents: 250)
        }) else {
            return
        }
        guard !Task.isCancelled, prependGeneration == gen, scopeGeneration == capturedScopeGen else { return }

        let req = FfiAgentStagePrependRequest(
            hostId: scope.hostId,
            agentId: scope.agentId,
            sinceRevision: capturedRevision,
            sinceAuxRevision: capturedAuxRevision > 0 ? capturedAuxRevision : nil,
            knownFirstTurnKey: knownFirstKey,
            knownSecondTurnKey: knownSecondKey,
            knownTailTurnKey: knownTailKey,
            knownTurnCount: knownTurnCount,
            knownLatestSeq: existingMeta.latestSeq,
            omitSessionDiffs: true
        )

        var elapsedMs: UInt64 = 0
        var attempt = 0

        while true {
            guard !Task.isCancelled, prependGeneration == gen, scopeGeneration == capturedScopeGen else { return }

            // If an event-bridge delta already delivered older turns concurrently, stop immediately.
            let landedConcurrently = (capturedOldestSeq > 0 && oldestLoadedSeq > 0 && oldestLoadedSeq < capturedOldestSeq)
                || !hasOlderHistory
                || prependCommitVersion != capturedPrependVersion
            if landedConcurrently {
                return
            }

            guard let delta = await executor.runCancellable(lane: lane, {
                core.agentStagePrependDelta(req: req)
            }) else {
                return
            }
            guard !Task.isCancelled, prependGeneration == gen, scopeGeneration == capturedScopeGen else { return }

            let landedDuringFfi = (capturedOldestSeq > 0 && oldestLoadedSeq > 0 && oldestLoadedSeq < capturedOldestSeq)
                || !hasOlderHistory
                || prependCommitVersion != capturedPrependVersion
            if landedDuringFfi {
                return
            }

            let fallbackSignalsHistoryProgress = delta.fallbackFull && (
                !delta.hasOlderHistory
                    || (capturedOldestSeq > 0 && delta.oldestLoadedSeq > 0 && delta.oldestLoadedSeq < capturedOldestSeq)
                    || delta.totalTurnCount < knownTurnCount
            )
            let deltaHasProgress = fallbackSignalsHistoryProgress
                || !delta.prependedTurns.isEmpty
                || (capturedOldestSeq > 0 && delta.oldestLoadedSeq > 0 && delta.oldestLoadedSeq < capturedOldestSeq)
                || !delta.hasOlderHistory
                || delta.windowStartTurnIndex < capturedWindowStart

            if deltaHasProgress || !requested || elapsedMs >= Self.remotePrependMaxWaitMs {
                let initialDrifted = revision != capturedRevision
                    || windowStartTurnIndex != capturedWindowStart
                    || auxRevision != capturedAuxRevision
                    || prependCommitVersion != capturedPrependVersion
                if !initialDrifted, let beforeCommit, !delta.prependedTurns.isEmpty {
                    await beforeCommit(delta.prependedTurns)
                    guard !Task.isCancelled,
                          prependGeneration == gen,
                          scopeGeneration == capturedScopeGen else {
                        return
                    }
                }
                let drifted = revision != capturedRevision
                    || windowStartTurnIndex != capturedWindowStart
                    || auxRevision != capturedAuxRevision
                    || prependCommitVersion != capturedPrependVersion
                if drifted || !applyPrependDelta(delta, omitSessionDiffs: req.omitSessionDiffs) {
                    let recoveryLimit = resolvedTurnLimit()
                    await refreshDelta(core: core, executor: executor, turnLimit: recoveryLimit, forceFull: true, lane: lane)
                }
                return
            }

            let scheduleIdx = min(attempt, Self.remotePrependBackoffMs.count - 1)
            let stepMs = min(Self.remotePrependBackoffMs[scheduleIdx], Self.remotePrependMaxWaitMs - elapsedMs)
            attempt += 1
            elapsedMs += stepMs
            do {
                try await Task.sleep(nanoseconds: stepMs * 1_000_000)
            } catch {
                return
            }
        }
    }

    /// Auto-paginates older history until a turn covering `targetSeq` is loaded in `turns` (or
    /// `maxPages` / the origin of history is reached), enabling Outline Rail, Stage Find, and
    /// Command Palette deep-links to jump seamlessly into unloaded turns.
    @discardableResult
    public func paginateUntilSeqLoaded(
        targetSeq: UInt64,
        maxPages: Int = 30,
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        pageSize: UInt32 = 24,
        lane: OrbitCoreLane = .userInitiated
    ) async -> Bool {
        guard targetSeq > 0 else { return !turns.isEmpty }
        let capturedScopeGen = scopeGeneration

        if stageMetadataStage == nil {
            await refreshDelta(core: core, executor: executor, lane: lane)
            guard !Task.isCancelled, scopeGeneration == capturedScopeGen else { return false }
        }
        if isSeqLoaded(targetSeq) {
            return true
        }

        // Wait briefly if a scroll-top `loadOlderTurns` is already in flight so we don't abort early.
        if isLoadingOlderTurns {
            var waitedMs: UInt64 = 0
            while isLoadingOlderTurns && waitedMs < 2_000 {
                guard !Task.isCancelled, scopeGeneration == capturedScopeGen else { return false }
                do {
                    try await Task.sleep(nanoseconds: 25_000_000)
                } catch {
                    return false
                }
                waitedMs += 25
            }
            guard !Task.isCancelled, scopeGeneration == capturedScopeGen else { return false }
            if isSeqLoaded(targetSeq) {
                return true
            }
        }

        let boundedPages = max(0, maxPages)
        for _ in 0..<boundedPages {
            guard !Task.isCancelled, scopeGeneration == capturedScopeGen else { return false }
            guard effectiveHasOlderHistory else { break }

            let prevOldest = oldestLoadedSeq
            let prevWindowStart = windowStartTurnIndex
            let prevTurnCount = turns.count
            let prevHasOlder = effectiveHasOlderHistory

            await loadOlderTurns(
                core: core,
                executor: executor,
                pageSize: pageSize,
                lane: lane
            )
            guard !Task.isCancelled, scopeGeneration == capturedScopeGen else { return false }
            if isSeqLoaded(targetSeq) {
                return true
            }

            let madeProgress = (oldestLoadedSeq > 0 && (prevOldest == 0 || oldestLoadedSeq < prevOldest))
                || windowStartTurnIndex < prevWindowStart
                || turns.count > prevTurnCount
                || effectiveHasOlderHistory != prevHasOlder
            if !madeProgress {
                break
            }
        }

        return isSeqLoaded(targetSeq)
    }

    private func isSeqLoaded(_ targetSeq: UInt64) -> Bool {
        guard !turns.isEmpty else { return false }
        // `oldestLoadedSeq` reflects the floor of Rust's full in-memory timeline, not just the
        // currently windowed turn slice — only trust it once `windowStartTurnIndex == 0`.
        if windowStartTurnIndex == 0 && oldestLoadedSeq > 0 && targetSeq >= oldestLoadedSeq {
            return true
        }
        if let firstAnchor = turns.first?.anchorSeq, firstAnchor > 0, targetSeq >= firstAnchor {
            return true
        }
        return turns.contains { turn in
            turn.anchorSeq == targetSeq || turn.forkUpToSeq == targetSeq
        }
    }
}
