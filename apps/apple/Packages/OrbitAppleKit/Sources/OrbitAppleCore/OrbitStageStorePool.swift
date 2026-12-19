import CoreGraphics
import Foundation
import Observation
import OrbitAppleDesign
import OrbitAppleLogic
import OrbitCoreFFI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Pooled Per-Session Observable Stage Store (Concurrent Stage + Subagent/Peer Isolation)

/// `@MainActor @Observable` transcript & decision store scoped strictly to a single
/// `(hostId, agentId)` session. Multiple `OrbitStageStore` instances can stay live concurrently
/// (e.g., Main Stage + inline Subagent/Peer pane on iPhone Duo, iPad Split, or macOS) without
/// clobbering revisions, scroll state, or pagination cursors.
@MainActor
@Observable
public final class OrbitStageStore {
    public let scope: OrbitSessionScopeKey
    @ObservationIgnored
    public let defaultTurnLimit: UInt32?

    public private(set) var stage: FfiAgentStage?
    public private(set) var hasLoadedStage: Bool = false
    public private(set) var turns: [FfiStageTurn] = []
    public private(set) var hasTurns: Bool = false
    public private(set) var outlineVersion: UInt64 = 0
    public private(set) var agentCard: FfiAgentCard?
    public private(set) var pendingPermissions: [FfiTimelineItem] = []
    public private(set) var pendingQuestions: [FfiTimelineItem] = []
    public private(set) var sessionTurnDiffs: [FfiDiffFile] = []
    public private(set) var insights: FfiSessionInsights?
    public private(set) var latestSeq: UInt64 = 0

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

    @ObservationIgnored
    public internal(set) var lastAccessedMs: Int64
    @ObservationIgnored
    public internal(set) var needsRefresh: Bool = false
    @ObservationIgnored
    private var hasExpandedWindow: Bool = false
    @ObservationIgnored
    private var lastOutlineSignature: Int? = nil
    @ObservationIgnored
    private var outlineSignatureByTurnKey: [String: Int] = [:]
    @ObservationIgnored
    private var turnVersionCounter: UInt64 = 0
    @ObservationIgnored
    private var turnVersionByKey: [String: UInt64] = [:]
    @ObservationIgnored
    public private(set) var cachedOrderedTurnKeys: [String] = []
    @ObservationIgnored
    public private(set) var subagentBearingTurnKeys: Set<String> = []
    @ObservationIgnored
    private var turnSearchIndexByKey: [String: String] = [:]
    @ObservationIgnored
    public private(set) var dirtySearchTurnKeys: Set<String> = []
    @ObservationIgnored
    private var deltaGeneration: UInt64 = 0
    @ObservationIgnored
    private var prependGeneration: UInt64 = 0
    @ObservationIgnored
    private var scopeGeneration: UInt64 = 0

    private static let remotePrependBackoffMs: [UInt64] = [25, 50, 80, 120]
    private static let remotePrependMaxWaitMs: UInt64 = 6_000

    public init(
        scope: OrbitSessionScopeKey,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        defaultTurnLimit: UInt32? = nil
    ) {
        self.scope = scope
        self.lastAccessedMs = nowMs
        self.defaultTurnLimit = defaultTurnLimit
    }

    public var effectiveHasOlderHistory: Bool {
        hasOlderTurns || hasOlderHistory
    }

    /// O(1) monotonic structural version for `turnKey`, bumped strictly when that turn's content
    /// changes so SwiftUI `.equatable()` skips all historical turns without deep recursive `FfiStageTurn ==`.
    public func turnVersion(for turnKey: String) -> UInt64 {
        turnVersionByKey[turnKey] ?? 0
    }

    /// Precomputed O(1) check whether a turn references live subagent wait/peer tools.
    public func turnNeedsLiveSubagents(for turnKey: String) -> Bool {
        subagentBearingTurnKeys.contains(turnKey)
    }

    /// Lazily computes and memoizes the flattened searchable text for `turn` on demand
    /// (e.g. when Stage Find `⌘F` is open), avoiding synchronous string concatenation on
    /// `@MainActor` during 32ms streaming `refreshDelta` ticks.
    public func searchText(for turn: FfiStageTurn) -> String {
        if !dirtySearchTurnKeys.contains(turn.key),
           let cached = turnSearchIndexByKey[turn.key] {
            return cached
        }
        let built = Self.buildTurnSearchText(for: turn)
        if !turn.key.isEmpty {
            turnSearchIndexByKey[turn.key] = built
            dirtySearchTurnKeys.remove(turn.key)
        }
        return built
    }

    /// Alias for `searchText(for:)` matching Stage Find query call sites.
    public func turnSearchText(for turn: FfiStageTurn) -> String {
        searchText(for: turn)
    }

    /// Lazily resolves and caches searchable text by `turnKey` when the turn is currently loaded.
    public func turnSearchText(for turnKey: String) -> String {
        if !dirtySearchTurnKeys.contains(turnKey),
           let cached = turnSearchIndexByKey[turnKey] {
            return cached
        }
        guard let turn = turns.first(where: { $0.key == turnKey }) else {
            return ""
        }
        return searchText(for: turn)
    }

    /// Builds a flattened searchable string across a turn's prompt, replies, thinking blocks,
    /// step summaries, tool parameters/outputs/diffs, notices, compactions, and wakeups.
    public static func buildTurnSearchText(for turn: FfiStageTurn) -> String {
        var chunks: [String] = []
        chunks.reserveCapacity(16)

        func appendChunk(_ raw: String?) {
            guard let raw, !raw.isEmpty else { return }
            chunks.append(raw)
        }

        func appendTimelineItem(_ item: FfiTimelineItem) {
            switch item {
            case let .userPrompt(_, _, text, displayText, _, _, _, _, _):
                let primary = displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : displayText
                appendChunk(OrbitStageParityLogic.stripLeadingOrbitProtocolBlocks(primary).text)
            case let .assistantThinking(_, _, text, _, _):
                appendChunk(text)
            case let .assistantMessage(_, _, text, _, _, _):
                appendChunk(text)
            case let .toolCall(_, _, _, summaryTitle, previewBody, detail, _, _, _):
                appendChunk(summaryTitle)
                appendChunk(previewBody)
                switch detail {
                case let .shell(command, _, _, outputPreview):
                    appendChunk(command)
                    appendChunk(outputPreview)
                case let .fileRead(path, _, _):
                    appendChunk(path)
                case let .fileEdit(path, unifiedDiff):
                    appendChunk(path)
                    appendChunk(unifiedDiff)
                case let .search(query, scope):
                    appendChunk(query)
                    appendChunk(scope)
                case let .subagent(_, role, promptPreview):
                    appendChunk(role)
                    appendChunk(promptPreview)
                case let .generic(toolName, argumentsJson):
                    appendChunk(toolName)
                    appendChunk(argumentsJson)
                }
            case let .notice(_, _, message, retry, _):
                appendChunk(message)
                appendChunk(retry?.summary)
                appendChunk(retry?.detail)
            case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, visibility, cleanText, _, _):
                if visibility != .hidden {
                    appendChunk(cleanText ?? OrbitStageParityLogic.extractCleanAgentMessageBody(text))
                }
            case .permissionRequest, .questionRequest:
                break
            }
        }

        if let prompt = turn.userPrompt {
            appendTimelineItem(prompt)
        }
        if let agentMsg = turn.agentMessage {
            appendTimelineItem(agentMsg)
        }

        let segments: [FfiTurnLiveSegment] = {
            if let display = turn.displaySegments, !display.isEmpty {
                return display
            }
            return turn.liveSegments
        }()

        if !segments.isEmpty {
            for seg in segments {
                switch seg {
                case let .assistantMessage(_, item),
                     let .agentMessage(_, item),
                     let .notice(_, item):
                    appendTimelineItem(item)
                case let .stepGroup(_, _, items, summary, _, _, _, _, _, _, _, _):
                    appendChunk(summary.label)
                    for item in items {
                        appendTimelineItem(item)
                    }
                case let .compaction(_, label),
                     let .wakeup(_, label):
                    appendChunk(label)
                }
            }
        } else {
            for item in turn.foldedSteps {
                appendTimelineItem(item)
            }
            if let reply = turn.terminalReply ?? turn.lastAssistantReply {
                appendTimelineItem(reply)
            }
            for notice in turn.notices {
                appendTimelineItem(notice)
            }
            for compaction in turn.compactions {
                appendChunk(compaction.label)
            }
        }

        return chunks.joined(separator: "\n")
    }

    private static func computeTurnNeedsLiveSubagents(_ turn: FfiStageTurn) -> Bool {
        let segments: [FfiTurnLiveSegment] = {
            if let display = turn.displaySegments, !display.isEmpty {
                return display
            }
            return turn.liveSegments
        }()
        if segments.isEmpty {
            for item in turn.foldedSteps {
                guard case let .toolCall(_, _, _, _, _, detail, _, _, _) = item else { continue }
                guard case let .generic(toolName, argumentsJson) = detail else { continue }
                if OrbitStageParityLogic.parseWaitAgentsToolCall(
                    toolName: toolName,
                    argumentsJson: argumentsJson
                ) != nil || OrbitStageParityLogic.classifyGenericSubagentTool(toolName) == .message {
                    return true
                }
            }
            return false
        }
        for seg in segments {
            guard case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _) = seg else { continue }
            for item in items {
                guard case let .toolCall(_, _, _, _, _, detail, _, _, _) = item else { continue }
                guard case let .generic(toolName, argumentsJson) = detail else { continue }
                if OrbitStageParityLogic.parseWaitAgentsToolCall(
                    toolName: toolName,
                    argumentsJson: argumentsJson
                ) != nil || OrbitStageParityLogic.classifyGenericSubagentTool(toolName) == .message {
                    return true
                }
            }
        }
        return false
    }

    /// Compares two `FfiAgentCard` values ignoring pure per-token `latestSeq` / `updatedAtRfc3339`
    /// bumps so 30Hz streaming chunks don't wake `agentCard` chrome observers (`JumpToLatest`,
    /// `LiveStallBanner`, `PendingDecisionsDeck`) when status/phase/cwd/model are unchanged.
    public static func agentCardEqualsStructurally(_ lhs: FfiAgentCard?, _ rhs: FfiAgentCard?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (var a?, let b?):
            a.latestSeq = b.latestSeq
            a.updatedAtRfc3339 = b.updatedAtRfc3339
            return a == b
        default:
            return false
        }
    }

    private static func outlineSignature(for turn: FfiStageTurn) -> Int {
        var hasher = Hasher()
        hasher.combine(turn.key)
        hasher.combine(turn.isCompactionCommand)
        hasher.combine(turn.hasError || turn.workSummaryIncludesFailure)
        hasher.combine(!turn.turnDiffs.isEmpty)
        if case let .userPrompt(_, _, text, displayText, _, _, _, _, _)? = turn.userPrompt {
            hasher.combine(displayText.isEmpty ? text.prefix(64) : displayText.prefix(64))
        } else {
            hasher.combine(0)
        }
        return hasher.finalize()
    }

    private func rebuildTurnIndices(for currentTurns: [FfiStageTurn], bumpAllVersions: Bool) {
        if bumpAllVersions {
            turnVersionByKey.removeAll(keepingCapacity: true)
            turnSearchIndexByKey.removeAll(keepingCapacity: true)
            dirtySearchTurnKeys.removeAll(keepingCapacity: true)
            for turn in currentTurns {
                turnVersionCounter &+= 1
                turnVersionByKey[turn.key] = turnVersionCounter
                if !turn.key.isEmpty {
                    dirtySearchTurnKeys.insert(turn.key)
                }
            }
        } else {
            let liveKeys = Set(currentTurns.map(\.key))
            turnSearchIndexByKey = turnSearchIndexByKey.filter { liveKeys.contains($0.key) }
            dirtySearchTurnKeys = dirtySearchTurnKeys.filter { liveKeys.contains($0) }
            var nextVersions: [String: UInt64] = Dictionary(minimumCapacity: currentTurns.count)
            for turn in currentTurns {
                if let existing = turnVersionByKey[turn.key] {
                    nextVersions[turn.key] = existing
                } else {
                    turnVersionCounter &+= 1
                    nextVersions[turn.key] = turnVersionCounter
                    turnSearchIndexByKey.removeValue(forKey: turn.key)
                    if !turn.key.isEmpty {
                        dirtySearchTurnKeys.insert(turn.key)
                    }
                }
            }
            turnVersionByKey = nextVersions
        }
        cachedOrderedTurnKeys = currentTurns.map(\.key)
        var nextSubagentKeys = Set<String>()
        var nextOutlineSigs: [String: Int] = Dictionary(minimumCapacity: currentTurns.count)
        var overallOutlineHasher = Hasher()
        overallOutlineHasher.combine(currentTurns.count)
        for turn in currentTurns {
            if Self.computeTurnNeedsLiveSubagents(turn) {
                nextSubagentKeys.insert(turn.key)
            }
            let turnSig = Self.outlineSignature(for: turn)
            nextOutlineSigs[turn.key] = turnSig
            overallOutlineHasher.combine(turnSig)
        }
        subagentBearingTurnKeys = nextSubagentKeys
        outlineSignatureByTurnKey = nextOutlineSigs
        let sig = overallOutlineHasher.finalize()
        if sig != lastOutlineSignature {
            lastOutlineSignature = sig
            outlineVersion &+= 1
        }
    }

    private func updateIncrementalTurnIndices(
        previousTurns: [FfiStageTurn],
        mergedTurns: [FfiStageTurn],
        replaceFrom: Int,
        changedTurns: [FfiStageTurn]
    ) {
        let keysChanged: Bool = {
            if previousTurns.count != mergedTurns.count { return true }
            for i in 0..<changedTurns.count {
                if previousTurns[replaceFrom + i].key != changedTurns[i].key {
                    return true
                }
            }
            return false
        }()

        // Prune removed tail keys if the slice shrank or keys shifted.
        if keysChanged {
            let liveKeys = Set(mergedTurns.map(\.key))
            turnVersionByKey = turnVersionByKey.filter { liveKeys.contains($0.key) }
            subagentBearingTurnKeys = subagentBearingTurnKeys.filter { liveKeys.contains($0) }
            outlineSignatureByTurnKey = outlineSignatureByTurnKey.filter { liveKeys.contains($0.key) }
            turnSearchIndexByKey = turnSearchIndexByKey.filter { liveKeys.contains($0.key) }
            dirtySearchTurnKeys = dirtySearchTurnKeys.filter { liveKeys.contains($0) }
            cachedOrderedTurnKeys = mergedTurns.map(\.key)
        }

        var outlineAffected = keysChanged
        for i in 0..<changedTurns.count {
            let turn = changedTurns[i]
            let prevTurn: FfiStageTurn? = (replaceFrom + i < previousTurns.count) ? previousTurns[replaceFrom + i] : nil
            if prevTurn == nil || prevTurn != turn {
                turnVersionCounter &+= 1
                turnVersionByKey[turn.key] = turnVersionCounter
                turnSearchIndexByKey.removeValue(forKey: turn.key)
                if !turn.key.isEmpty {
                    dirtySearchTurnKeys.insert(turn.key)
                }
                if Self.computeTurnNeedsLiveSubagents(turn) {
                    subagentBearingTurnKeys.insert(turn.key)
                } else {
                    subagentBearingTurnKeys.remove(turn.key)
                }
                let turnSig = Self.outlineSignature(for: turn)
                if outlineSignatureByTurnKey[turn.key] != turnSig {
                    outlineSignatureByTurnKey[turn.key] = turnSig
                    outlineAffected = true
                }
            }
        }

        if outlineAffected {
            var overallOutlineHasher = Hasher()
            overallOutlineHasher.combine(mergedTurns.count)
            for turn in mergedTurns {
                overallOutlineHasher.combine(outlineSignatureByTurnKey[turn.key] ?? Self.outlineSignature(for: turn))
            }
            let sig = overallOutlineHasher.finalize()
            if sig != lastOutlineSignature {
                lastOutlineSignature = sig
                outlineVersion &+= 1
            }
        }
    }

    private func updatePrependedTurnIndices(prependedTurns: [FfiStageTurn], mergedTurns: [FfiStageTurn]) {
        for turn in prependedTurns {
            turnVersionCounter &+= 1
            turnVersionByKey[turn.key] = turnVersionCounter
            turnSearchIndexByKey.removeValue(forKey: turn.key)
            if !turn.key.isEmpty {
                dirtySearchTurnKeys.insert(turn.key)
            }
            if Self.computeTurnNeedsLiveSubagents(turn) {
                subagentBearingTurnKeys.insert(turn.key)
            } else {
                subagentBearingTurnKeys.remove(turn.key)
            }
            outlineSignatureByTurnKey[turn.key] = Self.outlineSignature(for: turn)
        }
        cachedOrderedTurnKeys = mergedTurns.map(\.key)
        var overallOutlineHasher = Hasher()
        overallOutlineHasher.combine(mergedTurns.count)
        for turn in mergedTurns {
            overallOutlineHasher.combine(outlineSignatureByTurnKey[turn.key] ?? Self.outlineSignature(for: turn))
        }
        let sig = overallOutlineHasher.finalize()
        if sig != lastOutlineSignature {
            lastOutlineSignature = sig
            outlineVersion &+= 1
        }
    }

    /// Bumps the scope generation so any in-flight remote pagination or adaptive backoff polling
    /// aborts cleanly on session switches or resets.
    public func invalidateScopeGeneration() {
        scopeGeneration &+= 1
        prependGeneration &+= 1
        if isLoadingOlderTurns { isLoadingOlderTurns = false }
    }

    /// Replaces the entire stage snapshot (full hydration / reset).
    public func applyFullStage(_ next: FfiAgentStage) {
        deltaGeneration &+= 1
        prependGeneration &+= 1
        scopeGeneration &+= 1
        needsRefresh = false
        hasExpandedWindow = false
        stage = next
        if !hasLoadedStage { hasLoadedStage = true }
        if turns != next.turns {
            turns = next.turns
            rebuildTurnIndices(for: next.turns, bumpAllVersions: true)
        }
        let nextHasTurns = !next.turns.isEmpty
        if hasTurns != nextHasTurns { hasTurns = nextHasTurns }
        if !Self.agentCardEqualsStructurally(agentCard, next.agent) { agentCard = next.agent }
        if pendingPermissions != next.pendingPermissions { pendingPermissions = next.pendingPermissions }
        if pendingQuestions != next.pendingQuestions { pendingQuestions = next.pendingQuestions }
        if sessionTurnDiffs != next.sessionTurnDiffs { sessionTurnDiffs = next.sessionTurnDiffs }
        if insights != next.insights { insights = next.insights }
        if latestSeq != next.latestSeq { latestSeq = next.latestSeq }
        if revision != next.revision { revision = next.revision }
        if auxRevision != 0 { auxRevision = 0 }
        if pendingPlanApproval != next.pendingPlanApproval { pendingPlanApproval = next.pendingPlanApproval }
        let count32 = UInt32(next.turns.count)
        if totalTurnCount != count32 { totalTurnCount = count32 }
        if windowStartTurnIndex != 0 { windowStartTurnIndex = 0 }
        if hasOlderTurns { hasOlderTurns = false }
        if hasOlderHistory { hasOlderHistory = false }
        let nextOldest = next.turns.first.map { Self.earliestSeq(in: $0) } ?? 0
        if oldestLoadedSeq != nextOldest { oldestLoadedSeq = nextOldest }
        if activeTurnKey != nil { activeTurnKey = nil }
        if loadError != nil { loadError = nil }
        if isHydrating { isHydrating = false }
        if isLoadingOlderTurns { isLoadingOlderTurns = false }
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
                needsRefresh = false
                return true
            }
            let sameAux = (delta.auxUnchanged && delta.auxRevision == auxRevision)
                || (delta.auxRevision == auxRevision
                    && delta.pendingPermissions == existing.pendingPermissions
                    && delta.pendingQuestions == existing.pendingQuestions
                    && delta.sessionTurnDiffs == existing.sessionTurnDiffs
                    && delta.insights == existing.insights
                    && delta.pendingPlanApproval == existing.pendingPlanApproval)
            let sameAgent = delta.agent == nil || delta.agent == existing.agent
            let sameWindow = delta.windowStartTurnIndex == windowStartTurnIndex
                && delta.totalTurnCount == totalTurnCount
                && delta.hasOlderTurns == hasOlderTurns
                && delta.hasOlderHistory == hasOlderHistory
                && delta.activeTurnKey == activeTurnKey
                && delta.latestSeq == existing.latestSeq
            if delta.revision == existing.revision
                && delta.changedTurns.isEmpty
                && sameAux
                && sameAgent
                && sameWindow {
                needsRefresh = false
                if loadError != nil { loadError = nil }
                if isHydrating { isHydrating = false }
                return true
            }
            if delta.windowStartTurnIndex != windowStartTurnIndex
                || Int(delta.replaceFromTurnIndex) > existing.turns.count {
                // Keep `needsRefresh = true` so exhausted retry budgets never silently stay stale.
                needsRefresh = true
                return false
            }
        }
        needsRefresh = false

        let replaceFrom = Int(delta.replaceFromTurnIndex)
        let canIncremental = !isFullRead && !delta.reset && existing != nil
            && replaceFrom <= (existing?.turns.count ?? 0)
        let mergedTurns: [FfiStageTurn]
        let turnsChanged: Bool
        if canIncremental, let currentTurns = existing?.turns {
            if delta.changedTurns.isEmpty && replaceFrom == currentTurns.count {
                mergedTurns = currentTurns
                turnsChanged = false
            } else {
                // O(changedSlice) equality check instead of O(N) deep equality across all historical turns.
                let oldTailCount = currentTurns.count - replaceFrom
                let sliceDiffers: Bool
                if oldTailCount != delta.changedTurns.count {
                    sliceDiffers = true
                } else {
                    var differs = false
                    for i in 0..<delta.changedTurns.count {
                        if currentTurns[replaceFrom + i] != delta.changedTurns[i] {
                            differs = true
                            break
                        }
                    }
                    sliceDiffers = differs
                }
                if sliceDiffers {
                    var updated: [FfiStageTurn] = []
                    updated.reserveCapacity(replaceFrom + delta.changedTurns.count)
                    updated.append(contentsOf: currentTurns.prefix(replaceFrom))
                    updated.append(contentsOf: delta.changedTurns)
                    mergedTurns = updated
                    turnsChanged = true
                } else {
                    mergedTurns = currentTurns
                    turnsChanged = false
                }
            }
        } else {
            mergedTurns = delta.changedTurns
            turnsChanged = (existing?.turns != mergedTurns)
        }

        // Detect head-prepend that arrived via a full/reset delta (e.g., async remote
        // `FetchTimelineBefore` page or drift fallback) so scroll anchor compensation always runs.
        // Mirrors Rust `stage_cache/views.rs` by falling back to `existing.turns[1].key` if the
        // previous first turn merged across a page boundary.
        var detectedPrependCount = 0
        if !canIncremental, let existingTurns = existing?.turns, !existingTurns.isEmpty {
            if let firstKey = existingTurns.first?.key,
               !firstKey.isEmpty,
               let shiftIndex = mergedTurns.firstIndex(where: { $0.key == firstKey }),
               shiftIndex > 0 {
                detectedPrependCount = shiftIndex
            } else if existingTurns.count > 1 {
                let secondKey = existingTurns[1].key
                if !secondKey.isEmpty,
                   let secondIndex = mergedTurns.firstIndex(where: { $0.key == secondKey }),
                   secondIndex > 1 {
                    detectedPrependCount = secondIndex - 1
                }
            }
        }

        let reuseAux = canIncremental && delta.auxUnchanged && delta.auxRevision == auxRevision
        let resolvedAgent = delta.agent ?? existing?.agent
        let permissions = reuseAux ? (existing?.pendingPermissions ?? delta.pendingPermissions) : delta.pendingPermissions
        let questions = reuseAux ? (existing?.pendingQuestions ?? delta.pendingQuestions) : delta.pendingQuestions
        let diffs = reuseAux ? (existing?.sessionTurnDiffs ?? delta.sessionTurnDiffs) : delta.sessionTurnDiffs
        let nextInsights = reuseAux ? (existing?.insights ?? delta.insights) : delta.insights
        let planApproval = reuseAux ? existing?.pendingPlanApproval : delta.pendingPlanApproval

        let nextStage = FfiAgentStage(
            revision: delta.revision,
            hostId: delta.hostId,
            agent: resolvedAgent,
            turns: mergedTurns,
            pendingPermissions: permissions,
            pendingQuestions: questions,
            sessionTurnDiffs: diffs,
            insights: nextInsights,
            latestSeq: delta.latestSeq,
            pendingPlanApproval: planApproval
        )
        let stageChanged = existing == nil
            || turnsChanged
            || !reuseAux
            || existing?.revision != delta.revision
            || existing?.latestSeq != delta.latestSeq
            || existing?.agent != resolvedAgent
        if stageChanged {
            stage = nextStage
        }
        if !hasLoadedStage {
            hasLoadedStage = true
        }
        if turnsChanged {
            let previousTurns = turns
            turns = mergedTurns
            if canIncremental {
                updateIncrementalTurnIndices(
                    previousTurns: previousTurns,
                    mergedTurns: mergedTurns,
                    replaceFrom: replaceFrom,
                    changedTurns: delta.changedTurns
                )
            } else {
                // Full/reset pull: preserve version numbers for unchanged historical turns so
                // their SwiftUI views still skip re-render cleanly.
                let previousByKey: [String: FfiStageTurn] = Dictionary(
                    previousTurns.map { ($0.key, $0) },
                    uniquingKeysWith: { _, latest in latest }
                )
                var nextVersions: [String: UInt64] = Dictionary(minimumCapacity: mergedTurns.count)
                for turn in mergedTurns {
                    if let prev = previousByKey[turn.key], prev == turn, let ver = turnVersionByKey[turn.key] {
                        nextVersions[turn.key] = ver
                    } else {
                        turnVersionCounter &+= 1
                        nextVersions[turn.key] = turnVersionCounter
                        turnSearchIndexByKey.removeValue(forKey: turn.key)
                        if !turn.key.isEmpty {
                            dirtySearchTurnKeys.insert(turn.key)
                        }
                    }
                }
                turnVersionByKey = nextVersions
                rebuildTurnIndices(for: mergedTurns, bumpAllVersions: false)
            }
        }
        let nextHasTurns = !mergedTurns.isEmpty
        if hasTurns != nextHasTurns {
            hasTurns = nextHasTurns
        }
        if !Self.agentCardEqualsStructurally(agentCard, resolvedAgent) {
            agentCard = resolvedAgent
        }
        if latestSeq != delta.latestSeq {
            latestSeq = delta.latestSeq
        }
        if revision != delta.revision {
            revision = delta.revision
        }
        if !reuseAux {
            if auxRevision != delta.auxRevision { auxRevision = delta.auxRevision }
            if pendingPermissions != permissions { pendingPermissions = permissions }
            if pendingQuestions != questions { pendingQuestions = questions }
            if sessionTurnDiffs != diffs { sessionTurnDiffs = diffs }
            if insights != nextInsights { insights = nextInsights }
            if pendingPlanApproval != planApproval { pendingPlanApproval = planApproval }
        }
        if windowStartTurnIndex != delta.windowStartTurnIndex {
            windowStartTurnIndex = delta.windowStartTurnIndex
        }
        if totalTurnCount != delta.totalTurnCount {
            totalTurnCount = delta.totalTurnCount
        }
        if hasOlderTurns != delta.hasOlderTurns {
            hasOlderTurns = delta.hasOlderTurns
        }
        if hasOlderHistory != delta.hasOlderHistory {
            hasOlderHistory = delta.hasOlderHistory
        }
        let resolvedOldest: UInt64 = {
            if delta.oldestLoadedSeq > 0 { return delta.oldestLoadedSeq }
            if let first = mergedTurns.first {
                let derived = Self.earliestSeq(in: first)
                if derived > 0 { return derived }
            }
            return oldestLoadedSeq
        }()
        if oldestLoadedSeq != resolvedOldest {
            oldestLoadedSeq = resolvedOldest
        }
        if activeTurnKey != delta.activeTurnKey {
            activeTurnKey = delta.activeTurnKey
        }
        if detectedPrependCount > 0 {
            lastPrependAddedTurnCount = detectedPrependCount
            prependCommitVersion &+= 1
        }
        if loadError != nil { loadError = nil }
        if isHydrating && (isFullRead || delta.revision > 0 || !mergedTurns.isEmpty || delta.latestSeq > 0) {
            isHydrating = false
        }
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
        let resolvedAgent = delta.agent ?? existing.agent
        let nextLatestSeq = max(delta.latestSeq, existing.latestSeq)
        let nextStage = FfiAgentStage(
            revision: delta.revision,
            hostId: delta.hostId,
            agent: resolvedAgent,
            turns: merged,
            pendingPermissions: permissions,
            pendingQuestions: questions,
            sessionTurnDiffs: diffs,
            insights: insights,
            latestSeq: nextLatestSeq,
            pendingPlanApproval: planApproval
        )
        let turnsMutated = !delta.prependedTurns.isEmpty || replaceHeadCount > 0 || !delta.tailChangedTurns.isEmpty
        if turnsMutated || !reuseAux || existing.revision != delta.revision || existing.latestSeq != nextLatestSeq || existing.agent != resolvedAgent {
            stage = nextStage
        }
        if !hasLoadedStage {
            hasLoadedStage = true
        }
        if turnsMutated {
            turns = merged
            updatePrependedTurnIndices(prependedTurns: delta.prependedTurns + delta.tailChangedTurns, mergedTurns: merged)
        }
        let nextHasTurns = !merged.isEmpty
        if hasTurns != nextHasTurns { hasTurns = nextHasTurns }
        if !Self.agentCardEqualsStructurally(agentCard, resolvedAgent) { agentCard = resolvedAgent }
        if latestSeq != nextLatestSeq { latestSeq = nextLatestSeq }
        if revision != delta.revision { revision = delta.revision }
        if !reuseAux {
            if auxRevision != delta.auxRevision { auxRevision = delta.auxRevision }
            if pendingPermissions != permissions { pendingPermissions = permissions }
            if pendingQuestions != questions { pendingQuestions = questions }
            if sessionTurnDiffs != diffs { sessionTurnDiffs = diffs }
            if self.insights != insights { self.insights = insights }
            if pendingPlanApproval != planApproval { pendingPlanApproval = planApproval }
        }
        if windowStartTurnIndex != delta.windowStartTurnIndex { windowStartTurnIndex = delta.windowStartTurnIndex }
        if totalTurnCount != delta.totalTurnCount { totalTurnCount = delta.totalTurnCount }
        if hasOlderTurns != delta.hasOlderTurns { hasOlderTurns = delta.hasOlderTurns }
        if hasOlderHistory != delta.hasOlderHistory { hasOlderHistory = delta.hasOlderHistory }
        let resolvedOldest: UInt64 = {
            if delta.oldestLoadedSeq > 0 { return delta.oldestLoadedSeq }
            if let first = merged.first {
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
        if let explicit { return explicit }
        guard let configured = defaultTurnLimit, configured > 0 else { return nil }
        // Once the user has paginated upward into older turns, keep the exact expanded turn count
        // (NOT `turns.count + 24`, which would force Rust `DeltaWindow::Relative`'s `prev <= start`
        // check to fail and trigger full resets on every streaming token!).
        if hasExpandedWindow || turns.count > Int(configured) {
            return windowStartTurnIndex == 0 ? nil : UInt32(max(Int(configured), turns.count))
        }
        return configured
    }

    /// Pulls the latest incremental delta off the main thread with generation & cursor-drift guarding.
    public func refreshDelta(
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        turnLimit: UInt32? = nil,
        forceFull: Bool = false,
        lane: OrbitCoreLane = .userInteractive,
        retryBudget: Int = 2
    ) async {
        deltaGeneration &+= 1
        let gen = deltaGeneration
        if stage == nil && !isHydrating {
            isHydrating = true
        }
        let isFull = forceFull || stage == nil
        let capturedRevision = revision
        let capturedWindowStart = windowStartTurnIndex
        let capturedAuxRevision = auxRevision
        let capturedPrependVersion = prependCommitVersion
        let effectiveLimit = resolvedTurnLimit(explicit: turnLimit)

        let req = FfiAgentStageDeltaRequest(
            hostId: scope.hostId,
            agentId: scope.agentId,
            sinceRevision: isFull ? 0 : capturedRevision,
            sinceAuxRevision: (!isFull && capturedAuxRevision > 0) ? capturedAuxRevision : nil,
            turnLimit: effectiveLimit,
            sinceWindowStartTurnIndex: isFull ? nil : capturedWindowStart
        )
        guard let delta = await executor.runCancellable(lane: lane, {
            core.agentStageDeltaRequest(req: req)
        }) else {
            return
        }
        guard !Task.isCancelled, deltaGeneration == gen else { return }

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
        lane: OrbitCoreLane = .userInitiated
    ) async {
        guard effectiveHasOlderHistory, !isLoadingOlderTurns, let existing = stage else { return }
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
            let olderSlice: [FfiStageTurn] = await executor.run(lane: lane) {
                core.agentStageTurnsSlice(
                    hostId: capturedHostId,
                    agentId: capturedAgentId,
                    startTurnIndex: nextStart,
                    count: sliceCount
                )
            }
            guard !Task.isCancelled, prependGeneration == gen, scopeGeneration == capturedScopeGen else { return }
            let expectedFirstKey = stage?.turns.first?.key
            let sliceContinuous = olderSlice.count == Int(sliceCount)
                && (expectedFirstKey == nil || olderSlice.last?.key != expectedFirstKey)
            if !olderSlice.isEmpty,
               sliceContinuous,
               windowStartTurnIndex == capturedWindowStart,
               let latestExisting = stage {
                let merged = olderSlice + latestExisting.turns
                let nextStage = FfiAgentStage(
                    revision: latestExisting.revision,
                    hostId: latestExisting.hostId,
                    agent: latestExisting.agent,
                    turns: merged,
                    pendingPermissions: latestExisting.pendingPermissions,
                    pendingQuestions: latestExisting.pendingQuestions,
                    sessionTurnDiffs: latestExisting.sessionTurnDiffs,
                    insights: latestExisting.insights,
                    latestSeq: latestExisting.latestSeq,
                    pendingPlanApproval: latestExisting.pendingPlanApproval
                )
                stage = nextStage
                if !hasLoadedStage { hasLoadedStage = true }
                turns = merged
                updatePrependedTurnIndices(prependedTurns: olderSlice, mergedTurns: merged)
                if !hasTurns { hasTurns = !merged.isEmpty }
                windowStartTurnIndex = nextStart
                hasOlderTurns = (nextStart > 0) || hasOlderHistory
                if oldestLoadedSeq == 0, let first = merged.first {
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
        let currentTurns = existing.turns

        let requested = await executor.run(lane: lane) {
            core.loadOlderAgentTimeline(hostId: capturedHostId, agentId: capturedAgentId, limitEvents: 250)
        }
        guard !Task.isCancelled, prependGeneration == gen, scopeGeneration == capturedScopeGen else { return }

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

            let delta = await executor.run(lane: lane) {
                core.agentStagePrependDelta(req: req)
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
                    || delta.totalTurnCount < UInt32(currentTurns.count)
            )
            let deltaHasProgress = fallbackSignalsHistoryProgress
                || !delta.prependedTurns.isEmpty
                || (capturedOldestSeq > 0 && delta.oldestLoadedSeq > 0 && delta.oldestLoadedSeq < capturedOldestSeq)
                || !delta.hasOlderHistory
                || delta.windowStartTurnIndex < capturedWindowStart

            if deltaHasProgress || !requested || elapsedMs >= Self.remotePrependMaxWaitMs {
                let drifted = revision != capturedRevision
                    || windowStartTurnIndex != capturedWindowStart
                    || auxRevision != capturedAuxRevision
                    || prependCommitVersion != capturedPrependVersion
                if drifted || !applyPrependDelta(delta) {
                    await refreshDelta(core: core, executor: executor, forceFull: true, lane: lane)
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

        if stage == nil {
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

/// Bounded LRU pool of `OrbitStageStore` instances keyed by `(hostId, agentId)`.
/// Keeps active Main Stage + concurrent Subagent/Peer panes isolated while capping memory.
@MainActor
@Observable
public final class OrbitStageStorePool {
    nonisolated public static let defaultMaxActiveStores: Int = 12

    public let maxActiveStores: Int
    @ObservationIgnored
    public let defaultTurnLimit: UInt32?
    public private(set) var storesByScope: [OrbitSessionScopeKey: OrbitStageStore] = [:]
    public private(set) var pinnedScopes: Set<OrbitSessionScopeKey> = []

    @ObservationIgnored
    private var untrackedStoresByScope: [OrbitSessionScopeKey: OrbitStageStore] = [:]
    @ObservationIgnored
    private var pinOwnersByScope: [OrbitSessionScopeKey: Set<String>] = [:]
    @ObservationIgnored
    private let clockMs: () -> Int64

    public init(
        maxActiveStores: Int = OrbitStageStorePool.defaultMaxActiveStores,
        defaultTurnLimit: UInt32? = nil,
        clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.maxActiveStores = max(2, maxActiveStores)
        self.defaultTurnLimit = defaultTurnLimit
        self.clockMs = clockMs
    }

    public func existingStore(for scope: OrbitSessionScopeKey) -> OrbitStageStore? {
        guard scope.isValid else { return nil }
        return storesByScope[scope]
    }

    /// Non-reactive lookup for views that already observe a specific `OrbitStageStore` directly,
    /// avoiding coarse invalidations whenever unrelated sessions enter or leave the pool.
    public func existingStoreUntracked(for scope: OrbitSessionScopeKey) -> OrbitStageStore? {
        guard scope.isValid else { return nil }
        return untrackedStoresByScope[scope]
    }

    @discardableResult
    public func store(for scope: OrbitSessionScopeKey) -> OrbitStageStore {
        let now = clockMs()
        guard scope.isValid else {
            return OrbitStageStore(scope: scope, nowMs: now, defaultTurnLimit: defaultTurnLimit)
        }
        if let existing = untrackedStoresByScope[scope] {
            existing.lastAccessedMs = now
            return existing
        }
        let created = OrbitStageStore(scope: scope, nowMs: now, defaultTurnLimit: defaultTurnLimit)
        untrackedStoresByScope[scope] = created
        storesByScope[scope] = created
        evictIfNeeded(protecting: scope)
        return created
    }

    public func isPinned(_ scope: OrbitSessionScopeKey) -> Bool {
        pinnedScopes.contains(scope)
    }

    /// Marks a scope as visibly mounted by `owner` (idempotent per `(scope, owner)` so repeated
    /// calls from the same surface never over-increment, while concurrent panes/windows sharing a
    /// session stay safely pinned until every owner unpins).
    public func pin(_ scope: OrbitSessionScopeKey, owner: String = "main") {
        guard scope.isValid else { return }
        var owners = pinOwnersByScope[scope] ?? []
        owners.insert(owner)
        pinOwnersByScope[scope] = owners
        if !pinnedScopes.contains(scope) {
            pinnedScopes.insert(scope)
        }
        storesByScope[scope]?.lastAccessedMs = clockMs()
    }

    public func unpin(_ scope: OrbitSessionScopeKey, owner: String = "main") {
        guard var owners = pinOwnersByScope[scope] else {
            if pinnedScopes.remove(scope) != nil {
                evictIfNeeded(protecting: nil)
            }
            return
        }
        owners.remove(owner)
        if !owners.isEmpty {
            pinOwnersByScope[scope] = owners
            return
        }
        pinOwnersByScope.removeValue(forKey: scope)
        if pinnedScopes.remove(scope) != nil {
            evictIfNeeded(protecting: nil)
        }
    }

    public func evict(_ scope: OrbitSessionScopeKey) {
        pinOwnersByScope.removeValue(forKey: scope)
        pinnedScopes.remove(scope)
        untrackedStoresByScope.removeValue(forKey: scope)?.invalidateScopeGeneration()
        storesByScope.removeValue(forKey: scope)
    }

    public func resetAll() {
        for store in untrackedStoresByScope.values {
            store.invalidateScopeGeneration()
        }
        pinOwnersByScope.removeAll()
        pinnedScopes.removeAll()
        untrackedStoresByScope.removeAll()
        storesByScope.removeAll()
    }

    /// Trims unpinned cached stage stores under OS memory warnings.
    public func trimForMemoryPressure(keeping extraProtected: Set<OrbitSessionScopeKey> = []) {
        let protected = pinnedScopes.union(extraProtected)
        let toEvict = untrackedStoresByScope.keys.filter { !protected.contains($0) }
        guard !toEvict.isEmpty else { return }
        for key in toEvict {
            untrackedStoresByScope.removeValue(forKey: key)?.invalidateScopeGeneration()
        }
        storesByScope = untrackedStoresByScope
    }

    /// Pulls incremental deltas strictly for visibly mounted (`pinnedScopes`) stores invalidated
    /// by a coalesced `OrbitCoreInvalidationBatch` (prioritizing `primaryScope` and running
    /// concurrently), while marking unpinned warm stores `needsRefresh = true` for lazy refresh.
    public func applyInvalidation(
        _ batch: OrbitCoreInvalidationBatch,
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        primaryScope: OrbitSessionScopeKey? = nil
    ) async {
        var pinnedTargets: [OrbitStageStore] = []
        for timelineKey in batch.timelines.keys {
            let scope = OrbitSessionScopeKey(hostId: timelineKey.hostId, agentId: timelineKey.agentId)
            guard let targetStore = storesByScope[scope] else { continue }
            if pinnedScopes.contains(scope) || scope == primaryScope {
                pinnedTargets.append(targetStore)
            } else {
                targetStore.needsRefresh = true
            }
        }
        guard !pinnedTargets.isEmpty else { return }
        if pinnedTargets.count == 1 {
            await pinnedTargets[0].refreshDelta(core: core, executor: executor)
            return
        }
        // Pull primary visible stage first, alongside any pinned aux panes concurrently.
        pinnedTargets.sort { lhs, rhs in
            lhs.scope == primaryScope && rhs.scope != primaryScope
        }
        await withTaskGroup(of: Void.self) { group in
            for targetStore in pinnedTargets {
                let lane: OrbitCoreLane = (targetStore.scope == primaryScope) ? .userInteractive : .userInitiated
                group.addTask { @MainActor in
                    await targetStore.refreshDelta(core: core, executor: executor, lane: lane)
                }
            }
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
            untrackedStoresByScope.removeValue(forKey: entry.key)?.invalidateScopeGeneration()
            storesByScope.removeValue(forKey: entry.key)
        }
    }
}

// MARK: - FFI Syntax Highlight Bridge (Keeps OrbitAppleDesign Free of Rust FFI Dependencies)

public extension OrbitSyntaxToken {
    init(ffi token: FfiHighlightedToken) {
        self.init(
            text: token.text,
            fgHex: token.fgHex,
            bold: token.bold,
            italic: token.italic,
            lightFgHex: token.lightFgHex
        )
    }
}

public extension OrbitSyntaxLine {
    init(ffi line: FfiHighlightedLine) {
        self.init(
            lineNumber: line.lineNumber,
            tokens: line.tokens.map(OrbitSyntaxToken.init(ffi:))
        )
    }
}

public extension OrbitHighlightedCodeBlock {
    init(ffi code: FfiHighlightedCode) {
        self.init(
            language: code.language,
            lines: code.lines.map(OrbitSyntaxLine.init(ffi:)),
            totalLines: code.totalLines,
            totalLinesExact: code.totalLinesExact,
            truncated: code.truncated
        )
    }
}

public extension OrbitSyntaxHighlightRenderer {
    static func attributedLine(
        tokens: [FfiHighlightedToken],
        fallbackText: String = "",
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil
    ) -> AttributedString {
        attributedLine(
            tokens: tokens.map(OrbitSyntaxToken.init(ffi:)),
            fallbackText: fallbackText,
            palette: palette,
            density: density,
            fontSize: fontSize
        )
    }

    static func attributedString(
        code: FfiHighlightedCode,
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil
    ) -> AttributedString {
        attributedString(
            code: OrbitHighlightedCodeBlock(ffi: code),
            palette: palette,
            density: density,
            fontSize: fontSize
        )
    }

    #if canImport(AppKit) || canImport(UIKit)
    static func nsAttributedLine(
        tokens: [FfiHighlightedToken],
        fallbackText: String = "",
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        nsAttributedLine(
            tokens: tokens.map(OrbitSyntaxToken.init(ffi:)),
            fallbackText: fallbackText,
            palette: palette,
            density: density,
            fontSize: fontSize,
            lineHeight: lineHeight
        )
    }

    static func nsAttributedString(
        code: FfiHighlightedCode,
        palette: OrbitPalette,
        density: OrbitPlatformDensity = .platformDefault,
        fontSize: CGFloat? = nil,
        lineHeight: CGFloat? = nil
    ) -> NSAttributedString {
        nsAttributedString(
            code: OrbitHighlightedCodeBlock(ffi: code),
            palette: palette,
            density: density,
            fontSize: fontSize,
            lineHeight: lineHeight
        )
    }
    #endif
}
