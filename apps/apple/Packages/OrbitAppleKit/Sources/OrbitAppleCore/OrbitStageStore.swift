import Foundation
import Observation
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Pooled Per-Session Observable Stage Store (Concurrent Stage + Subagent/Peer Isolation)

/// Per-turn `@Observable` box isolating 30Hz streaming tail mutations to ONLY the mounted view
/// row observing that specific turn (`OrbitMacStageConversationView.body` and `N - 1` historical
/// turn rows read `turnSlots` / `turnUntracked` and stay at 0 re-evaluations per streaming delta).
@MainActor
@Observable
public final class OrbitStageTurnSlot: Identifiable {
    public let key: String
    @ObservationIgnored
    private var rawTurn: FfiStageTurn
    @ObservationIgnored
    private var rawTurnVersion: UInt64
    @ObservationIgnored
    internal var layoutChromeSignature: Int
    public private(set) var slotRevision: UInt64 = 0

    public nonisolated var id: String { key }

    public var turn: FfiStageTurn {
        _ = slotRevision
        return rawTurn
    }

    public var turnVersion: UInt64 {
        _ = slotRevision
        return rawTurnVersion
    }

    public var turnUntracked: FfiStageTurn {
        rawTurn
    }

    public var turnVersionUntracked: UInt64 {
        rawTurnVersion
    }

    public init(turn: FfiStageTurn, turnVersion: UInt64, layoutChromeSignature: Int) {
        self.key = turn.key
        self.rawTurn = turn
        self.rawTurnVersion = turnVersion
        self.layoutChromeSignature = layoutChromeSignature
    }

    @discardableResult
    internal func update(
        turn nextTurn: FfiStageTurn,
        turnVersion nextVersion: UInt64,
        layoutChromeSignature nextChromeSig: Int
    ) -> Bool {
        let chromeChanged = (layoutChromeSignature != nextChromeSig)
        layoutChromeSignature = nextChromeSig
        if rawTurnVersion != nextVersion || !OrbitStageStore.turnsEqualFast(rawTurn, nextTurn) {
            rawTurn = nextTurn
            rawTurnVersion = nextVersion
            slotRevision &+= 1
        }
        return chromeChanged
    }
}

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

    @ObservationIgnored
    internal var stageMetadataStage: FfiAgentStage?
    /// Monotonic version bumped ONLY when stage metadata/aux changes or `stageMetadataStage`
    /// transitions `nil <-> non-nil` (NEVER on pure 30Hz streaming tail token deltas).
    public private(set) var stageMetadataVersion: UInt64 = 0
    public internal(set) var hasLoadedStage: Bool = false
    /// Sole uniquely-referenced (`refcount == 1`) turn buffer so in-place tail updates
    /// (`turns[idx] = updatedTurn`) avoid O(N) COW array copies on streaming tokens.
    public internal(set) var turns: [FfiStageTurn] = []
    public internal(set) var hasTurns: Bool = false
    public private(set) var outlineVersion: UInt64 = 0
    /// Monotonic counter bumped strictly when turn keys are added, removed, or reordered —
    /// NEVER on tail streaming text deltas — so scroll observers avoid O(N) `[String]` diffs at 30Hz.
    public private(set) var turnsOrderVersion: UInt64 = 0
    /// Per-turn observable slot boxes updated strictly when `turnsOrderVersion` advances (or initial
    /// hydration); in-place tail streaming updates mutate `slot.turn` directly without touching this array.
    public private(set) var turnSlots: [OrbitStageTurnSlot] = []
    /// Bumped strictly when a turn's outer layout chrome (visibility/suppression, opening bubble,
    /// footer eligibility, or heavy-transcript segment threshold) changes — NEVER on routine 30Hz tokens.
    public private(set) var turnLayoutChromeVersion: UInt64 = 0
    /// Bumped strictly when `subagentBearingTurnKeys` or `inlineAgentEmbedTurnKeys` gains/loses a turn.
    public private(set) var subagentPresenceVersion: UInt64 = 0
    @ObservationIgnored
    private var turnSlotByKey: [String: OrbitStageTurnSlot] = [:]
    @ObservationIgnored
    private var lastTrackedSubagentKeys: Set<String> = []
    @ObservationIgnored
    private var lastTrackedInlineEmbedKeys: Set<String> = []
    @ObservationIgnored
    private var lastHeavyTranscriptFlag: Bool = false
    /// Incrementally maintained sum of top-level segments across `turnSlots` (`@ObservationIgnored`
    /// so 30Hz streaming segment count changes never cause whole-Stage invalidations).
    @ObservationIgnored
    private var totalTopLevelSegments: Int = 0
    /// Incremental O(1) compaction watermark updated only when turns mutate (eliminating 31.25Hz
    /// full-transcript reverse scans in `recordLatestCompactionSeq`).
    @ObservationIgnored
    public internal(set) var latestCompactionSeq: UInt64 = 0
    public internal(set) var agentCard: FfiAgentCard?
    public internal(set) var pendingPermissions: [FfiTimelineItem] = []
    public internal(set) var pendingQuestions: [FfiTimelineItem] = []
    public internal(set) var sessionTurnDiffs: [FfiDiffFile] = []
    public internal(set) var insights: FfiSessionInsights? {
        didSet {
            cachedStableSubagentIdentities = Self.buildStableSubagentIdentities(insights?.subagents ?? [])
        }
    }
    /// Pre-stripped identity-only projection of `insights?.subagents` rebuilt strictly when `insights`
    /// changes so 30Hz streaming frames never re-clone the subagent array on every Stage body pass.
    @ObservationIgnored
    public private(set) var cachedStableSubagentIdentities: [FfiSessionSubagentEntry] = []

    private static func buildStableSubagentIdentities(
        _ entries: [FfiSessionSubagentEntry]
    ) -> [FfiSessionSubagentEntry] {
        guard !entries.isEmpty else { return [] }
        return entries.map { entry in
            FfiSessionSubagentEntry(
                id: entry.id,
                role: entry.role,
                promptPreview: "",
                status: .completed,
                childAgentId: entry.childAgentId,
                providerSubagentId: entry.providerSubagentId,
                lastSeq: 0,
                hostId: entry.hostId,
                hostName: entry.hostName,
                parentAgentId: entry.parentAgentId,
                parentHostId: entry.parentHostId,
                depth: entry.depth,
                lineage: [],
                avatarSlug: entry.avatarSlug,
                provider: entry.provider,
                model: entry.model,
                updatedAtMs: nil
            )
        }
    }
    public internal(set) var latestSeq: UInt64 = 0

    public internal(set) var revision: UInt64 = 0
    public internal(set) var auxRevision: UInt64 = 0
    public internal(set) var windowStartTurnIndex: UInt32 = 0
    public internal(set) var totalTurnCount: UInt32 = 0
    public internal(set) var hasOlderTurns: Bool = false
    public internal(set) var hasOlderHistory: Bool = false
    public internal(set) var oldestLoadedSeq: UInt64 = 0
    public internal(set) var activeTurnKey: String?
    public internal(set) var pendingPlanApproval: FfiPendingPlanApproval?
    public private(set) var isHydrating: Bool = false
    /// True while a previously cached (unpinned) stage store is reconciling its stale snapshot
    /// after being re-attached on session switch, preventing stale-frame auto-expand / collapse animations.
    public private(set) var isAwaitingStaleRefresh: Bool = false
    public internal(set) var isLoadingOlderTurns: Bool = false
    public private(set) var loadError: String?
    public internal(set) var prependCommitVersion: UInt64 = 0
    public internal(set) var lastPrependAddedTurnCount: Int = 0

    /// Reconstructs `FfiAgentStage` on demand from `stageMetadataStage` (`turns: []`) + live `turns`.
    /// Never retains `self.turns` inside `stageMetadataStage`, preserving `refcount == 1` on `turns`.
    public var stage: FfiAgentStage? {
        _ = stageMetadataVersion
        guard var meta = stageMetadataStage else { return nil }
        meta.turns = turns
        return meta
    }

    @ObservationIgnored
    public internal(set) var lastAccessedMs: Int64
    @ObservationIgnored
    public internal(set) var needsRefresh: Bool = false
    @ObservationIgnored
    internal var hasExpandedWindow: Bool = false
    @ObservationIgnored
    internal var indexMaps = OrbitStageTurnIndexMaps()
    @ObservationIgnored
    internal var deltaGeneration: UInt64 = 0
    @ObservationIgnored
    internal var prependGeneration: UInt64 = 0
    @ObservationIgnored
    internal var scopeGeneration: UInt64 = 0

    private final class InFlightFullHydration: @unchecked Sendable {
        let turnLimit: UInt32?
        let lane: OrbitCoreLane
        let includesOpenTimeline: Bool
        let task: Task<FfiAgentStageDelta?, Never>
        private let lock = NSLock()
        private var waiters: Int = 1
        private var isCancelled: Bool = false

        init(
            turnLimit: UInt32?,
            lane: OrbitCoreLane,
            includesOpenTimeline: Bool,
            task: Task<FfiAgentStageDelta?, Never>
        ) {
            self.turnLimit = turnLimit
            self.lane = lane
            self.includesOpenTimeline = includesOpenTimeline
            self.task = task
        }

        func tryAddWaiter() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !isCancelled, waiters > 0 else { return false }
            waiters += 1
            return true
        }

        func releaseWaiter(cancelIfLast: Bool) {
            lock.lock()
            waiters = max(0, waiters - 1)
            let shouldCancel = cancelIfLast && waiters == 0 && !isCancelled
            if shouldCancel {
                isCancelled = true
            }
            lock.unlock()
            if shouldCancel {
                task.cancel()
            }
        }

        func cancelAll() {
            lock.lock()
            waiters = 0
            let shouldCancel = !isCancelled
            isCancelled = true
            lock.unlock()
            if shouldCancel {
                task.cancel()
            }
        }
    }

    @ObservationIgnored
    private var inFlightFullHydration: InFlightFullHydration?

    public var cachedOrderedTurnKeys: [String] { indexMaps.cachedOrderedTurnKeys }
    public var subagentBearingTurnKeys: Set<String> { indexMaps.subagentBearingTurnKeys }
    public var inlineAgentEmbedTurnKeys: Set<String> { indexMaps.inlineAgentEmbedTurnKeys }
    public var dirtySearchTurnKeys: Set<String> { indexMaps.dirtySearchTurnKeys }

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

    /// O(1) revision-first turn comparison: when Rust stamps monotonic `turnRevision > 0` on both
    /// turns, compares `(turnRevision, key, turnIndex, trailingActivityStartedAtMs)` without
    /// recursively walking potentially dozens of `StepGroup`s and thousands of highlighted tokens.
    public static func turnsEqualFast(_ lhs: FfiStageTurn, _ rhs: FfiStageTurn) -> Bool {
        if lhs.turnRevision > 0 && rhs.turnRevision > 0 {
            return lhs.turnRevision == rhs.turnRevision
                && lhs.key == rhs.key
                && lhs.turnIndex == rhs.turnIndex
                && lhs.trailingActivityStartedAtMs == rhs.trailingActivityStartedAtMs
        }
        return lhs == rhs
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

    internal func syncIndexVersions() {
        if outlineVersion != indexMaps.outlineVersion {
            outlineVersion = indexMaps.outlineVersion
        }
        if turnsOrderVersion != indexMaps.turnsOrderVersion {
            turnsOrderVersion = indexMaps.turnsOrderVersion
        }
        if indexMaps.subagentBearingTurnKeys != lastTrackedSubagentKeys
            || indexMaps.inlineAgentEmbedTurnKeys != lastTrackedInlineEmbedKeys {
            lastTrackedSubagentKeys = indexMaps.subagentBearingTurnKeys
            lastTrackedInlineEmbedKeys = indexMaps.inlineAgentEmbedTurnKeys
            subagentPresenceVersion &+= 1
        }
    }

    internal static func turnTopLevelSegmentCount(_ turn: FfiStageTurn) -> Int {
        if let display = turn.displaySegments, !display.isEmpty {
            return display.count
        }
        if !turn.liveSegments.isEmpty {
            return turn.liveSegments.count
        }
        var total = 0
        if !turn.foldedSteps.isEmpty { total += 1 }
        total += turn.compactions.count + turn.notices.count
        if turn.terminalReply != nil || turn.lastAssistantReply != nil { total += 1 }
        return total
    }

    internal static func isUnsuppressedStageAgentMessage(_ item: FfiTimelineItem) -> Bool {
        guard case let .agentMessage(_, _, kind, _, _, _, _, _, _, _, _, _, permCtx, _, _, _, _, _, _, visibility, _, _, _) = item else {
            return false
        }
        if visibility == .directPromptBubble {
            return true
        }
        if visibility == .inlineCard && kind == .heartbeat && permCtx == nil {
            return true
        }
        return false
    }

    internal static func computeTurnLayoutChromeSignature(_ turn: FfiStageTurn) -> Int {
        var h = Hasher()
        if let prompt = turn.userPrompt,
           case let .userPrompt(_, _, text, displayText, _, badges, _, blocks, _) = prompt {
            h.combine(1)
            let hasContent = !blocks.isEmpty
                || !badges.isEmpty
                || displayText.contains(where: { !$0.isWhitespace })
                || text.contains(where: { !$0.isWhitespace })
            h.combine(hasContent)
        } else {
            h.combine(0)
        }
        h.combine(turn.isCompactionCommand)
        h.combine(!turn.compactions.isEmpty)
        h.combine(!turn.turnDiffs.isEmpty)
        h.combine(!turn.foldedSteps.isEmpty)
        h.combine(!turn.notices.isEmpty)
        h.combine(turn.hasVisibleBody)
        h.combine((turn.forkUpToSeq ?? 0) > 0)
        if let msg = turn.agentMessage,
           case let .agentMessage(_, _, kind, _, _, _, _, _, _, _, _, text, permCtx, _, _, _, _, _, _, visibility, cleanText, blocks, _) = msg {
            h.combine(1)
            h.combine(kind)
            h.combine(visibility)
            h.combine(permCtx != nil)
            h.combine(text.contains(where: { !$0.isWhitespace }))
            h.combine((cleanText ?? "").contains(where: { !$0.isWhitespace }))
            h.combine(!blocks.isEmpty)
        } else {
            h.combine(0)
        }
        let segments: [FfiTurnLiveSegment] = (turn.displaySegments?.isEmpty == false)
            ? (turn.displaySegments ?? [])
            : turn.liveSegments
        h.combine(!segments.isEmpty)
        var allCompactions = !segments.isEmpty
        var hasUnsuppressedSegment = false
        var hasVisibleBodySegment = false
        for seg in segments {
            switch seg {
            case .compaction:
                hasUnsuppressedSegment = true
                hasVisibleBodySegment = true
            case .wakeup:
                allCompactions = false
                hasUnsuppressedSegment = true
                hasVisibleBodySegment = true
            case let .assistantMessage(_, item):
                allCompactions = false
                hasUnsuppressedSegment = true
                if case let .assistantMessage(_, _, text, _, blocks, _) = item,
                   (!blocks.isEmpty || text.contains(where: { !$0.isWhitespace })) {
                    hasVisibleBodySegment = true
                }
            case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _):
                allCompactions = false
                hasUnsuppressedSegment = true
                if !items.isEmpty {
                    hasVisibleBodySegment = true
                }
            case let .notice(_, item):
                allCompactions = false
                hasUnsuppressedSegment = true
                if case let .notice(_, _, message, _, _) = item,
                   message.contains(where: { !$0.isWhitespace }) {
                    hasVisibleBodySegment = true
                }
            case let .agentMessage(_, item):
                allCompactions = false
                if isUnsuppressedStageAgentMessage(item) {
                    hasUnsuppressedSegment = true
                    if case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, visibility, cleanText, blocks, _) = item,
                       visibility != .directPromptBubble,
                       (!blocks.isEmpty || (cleanText ?? text).contains(where: { !$0.isWhitespace })) {
                        hasVisibleBodySegment = true
                    }
                }
            }
        }
        h.combine(allCompactions)
        h.combine(hasUnsuppressedSegment)
        h.combine(hasVisibleBodySegment)

        let hasReplyBody: Bool = {
            if let rep = turn.terminalReply ?? turn.lastAssistantReply,
               case let .assistantMessage(_, _, text, _, blocks, _) = rep {
                return !blocks.isEmpty || text.contains(where: { !$0.isWhitespace })
            }
            return false
        }()
        let hasTimestampOrReply = (turn.completedAtMs ?? turn.latestActivityMs ?? turn.startedAtMs) != nil
            || (turn.footerReplyText?.contains(where: { !$0.isWhitespace }) == true)
            || hasReplyBody
        h.combine(hasTimestampOrReply)
        return h.finalize()
    }

    internal func recomputeLatestCompactionSeq() {
        var maxSeq: UInt64 = 0
        for turn in turns.reversed() where !turn.compactions.isEmpty {
            if let top = turn.compactions.map(\.seq).max(), top > maxSeq {
                maxSeq = top
                break
            }
        }
        latestCompactionSeq = maxSeq
    }

    internal func absorbCompactionSeqs(from changedTurns: [FfiStageTurn], mayHaveShrunk: Bool) {
        if mayHaveShrunk {
            recomputeLatestCompactionSeq()
            return
        }
        for turn in changedTurns where !turn.compactions.isEmpty {
            for c in turn.compactions where c.seq > latestCompactionSeq {
                latestCompactionSeq = c.seq
            }
        }
    }

    internal func reconcileTurnSlotsFull() {
        var nextSlots: [OrbitStageTurnSlot] = []
        nextSlots.reserveCapacity(turns.count)
        var nextByKey: [String: OrbitStageTurnSlot] = Dictionary(minimumCapacity: turns.count)
        var anyChromeChanged = (turns.count != turnSlots.count)
        var totalSegments = 0

        for (idx, turn) in turns.enumerated() {
            totalSegments += Self.turnTopLevelSegmentCount(turn)
            let ver = indexMaps.turnVersion(for: turn.key)
            let chromeSig = Self.computeTurnLayoutChromeSignature(turn)
            if let existing = turnSlotByKey[turn.key] {
                if !anyChromeChanged, idx < turnSlots.count, turnSlots[idx] !== existing {
                    anyChromeChanged = true
                }
                if existing.update(turn: turn, turnVersion: ver, layoutChromeSignature: chromeSig) {
                    anyChromeChanged = true
                }
                nextSlots.append(existing)
                nextByKey[turn.key] = existing
            } else {
                anyChromeChanged = true
                let created = OrbitStageTurnSlot(
                    turn: turn,
                    turnVersion: ver,
                    layoutChromeSignature: chromeSig
                )
                nextSlots.append(created)
                nextByKey[turn.key] = created
            }
        }

        totalTopLevelSegments = totalSegments
        let isHeavy = turns.count >= 4 && totalTopLevelSegments > 16
        if isHeavy != lastHeavyTranscriptFlag {
            lastHeavyTranscriptFlag = isHeavy
            anyChromeChanged = true
        }

        turnSlotByKey = nextByKey
        let orderDiffered = turnSlots.count != nextSlots.count
            || zip(turnSlots, nextSlots).contains(where: { $0 !== $1 })
        if orderDiffered {
            turnSlots = nextSlots
        }
        if anyChromeChanged || orderDiffered {
            turnLayoutChromeVersion &+= 1
        }
        recomputeLatestCompactionSeq()
    }

    internal func reconcileTurnSlotsIncrementalTail(
        replaceFrom: Int,
        changedTurns: [FfiStageTurn],
        mutation: OrbitTailSliceMutationResult,
        previousCount: Int
    ) {
        if mutation.keysChanged || turnSlots.count != turns.count {
            reconcileTurnSlotsFull()
            return
        }
        var anyChromeChanged = false
        for offset in 0..<changedTurns.count where offset < mutation.itemChanged.count && mutation.itemChanged[offset] {
            let idx = replaceFrom + offset
            guard idx >= 0, idx < turns.count, idx < turnSlots.count else {
                reconcileTurnSlotsFull()
                return
            }
            let turn = turns[idx]
            let slot = turnSlots[idx]
            guard slot.key == turn.key else {
                reconcileTurnSlotsFull()
                return
            }
            let ver = indexMaps.turnVersion(for: turn.key)
            let chromeSig = Self.computeTurnLayoutChromeSignature(turn)
            // Read previous segment count BEFORE `slot.update` and apply delta unconditionally
            // (`slot.update` returns chrome change, NOT whether segment count changed).
            let oldSegCount = Self.turnTopLevelSegmentCount(slot.turnUntracked)
            let newSegCount = Self.turnTopLevelSegmentCount(turn)
            if slot.update(turn: turn, turnVersion: ver, layoutChromeSignature: chromeSig) {
                anyChromeChanged = true
            }
            totalTopLevelSegments += (newSegCount - oldSegCount)
        }
        let isHeavy = turns.count >= 4 && totalTopLevelSegments > 16
        if isHeavy != lastHeavyTranscriptFlag {
            lastHeavyTranscriptFlag = isHeavy
            anyChromeChanged = true
        }
        if anyChromeChanged {
            turnLayoutChromeVersion &+= 1
        }
        absorbCompactionSeqs(from: changedTurns, mayHaveShrunk: turns.count < previousCount)
    }

    internal func updateStageMetadata(
        revision nextRevision: UInt64,
        hostId nextHostId: String,
        agent nextAgent: FfiAgentCard?,
        pendingPermissions nextPermissions: [FfiTimelineItem],
        pendingQuestions nextQuestions: [FfiTimelineItem],
        sessionTurnDiffs nextDiffs: [FfiDiffFile],
        insights nextInsights: FfiSessionInsights,
        latestSeq nextLatestSeq: UInt64,
        pendingPlanApproval nextPlanApproval: FfiPendingPlanApproval?,
        bumpMetadataVersion: Bool
    ) {
        stageMetadataStage = FfiAgentStage(
            revision: nextRevision,
            hostId: nextHostId,
            agent: nextAgent,
            turns: [],
            pendingPermissions: nextPermissions,
            pendingQuestions: nextQuestions,
            sessionTurnDiffs: nextDiffs,
            insights: nextInsights,
            latestSeq: nextLatestSeq,
            pendingPlanApproval: nextPlanApproval
        )
        if bumpMetadataVersion {
            stageMetadataVersion &+= 1
        }
    }

    /// Bumps the scope generation so any in-flight remote pagination or adaptive backoff polling
    /// aborts cleanly on session switches or resets.
    public func invalidateScopeGeneration() {
        scopeGeneration &+= 1
        prependGeneration &+= 1
        inFlightFullHydration?.cancelAll()
        inFlightFullHydration = nil
        if isLoadingOlderTurns { isLoadingOlderTurns = false }
    }

    /// Synchronously reconciles a cached stage store right before re-attaching it on session
    /// switch using the freshest known fleet `FfiAgentCard`. Prevents Frame-0 renders from treating
    /// a session that finished or progressed in the background as still actively running.
    public func prepareForReattach(latestKnownAgentCard: FfiAgentCard?) {
        let hasCachedSnapshot = !turns.isEmpty || stageMetadataStage != nil
        var agentStatusChanged = false
        if let latest = latestKnownAgentCard {
            let isFresherOrDifferentActivity = latest.latestSeq > latestSeq
                || latest.isForegroundRunning != agentCard?.isForegroundRunning
                || latest.isAwaitingPermission != agentCard?.isAwaitingPermission
            if isFresherOrDifferentActivity {
                agentStatusChanged = true
                if !Self.agentCardEqualsStructurally(agentCard, latest) {
                    agentCard = latest
                }
                if stageMetadataStage != nil {
                    stageMetadataStage?.agent = latest
                    stageMetadataVersion &+= 1
                }
                if !latest.isForegroundRunning && !latest.isAwaitingPermission {
                    if activeTurnKey != nil {
                        activeTurnKey = nil
                    }
                    if latest.latestSeq > latestSeq {
                        if !pendingPermissions.isEmpty { pendingPermissions = [] }
                        if !pendingQuestions.isEmpty { pendingQuestions = [] }
                    }
                }
            }
        }
        if hasCachedSnapshot && (needsRefresh || agentStatusChanged) {
            if !isAwaitingStaleRefresh {
                isAwaitingStaleRefresh = true
            }
        } else if isAwaitingStaleRefresh {
            isAwaitingStaleRefresh = false
        }
    }

    /// Replaces the entire stage snapshot (full hydration / reset).
    /// When re-applying for the same agent and `resetPagination == false`, preserves existing
    /// pagination state (`hasOlderTurns`, `hasOlderHistory`, `windowStartTurnIndex`) and only bumps
    /// `turnVersion` for turns whose `FfiStageTurn` actually changed.
    public func applyFullStage(_ next: FfiAgentStage, resetPagination: Bool = false) {
        deltaGeneration &+= 1
        prependGeneration &+= 1
        scopeGeneration &+= 1
        inFlightFullHydration?.cancelAll()
        inFlightFullHydration = nil
        needsRefresh = false

        let existingMeta = stageMetadataStage
        let isSameAgent: Bool = {
            guard let existingMeta, existingMeta.hostId == next.hostId else { return false }
            switch (existingMeta.agent?.agentId, next.agent?.agentId) {
            case let (a?, b?): return a == b
            case (nil, nil): return true
            case let (nil, b?): return b == scope.agentId
            case let (a?, nil): return a == scope.agentId
            }
        }()
        let preservePagination = isSameAgent && !resetPagination
        if !preservePagination {
            hasExpandedWindow = false
        }

        let agentStructurallyChanged = !Self.agentCardEqualsStructurally(existingMeta?.agent, next.agent)
        let auxChanged = existingMeta == nil
            || existingMeta?.hostId != next.hostId
            || existingMeta?.pendingPermissions != next.pendingPermissions
            || existingMeta?.pendingQuestions != next.pendingQuestions
            || existingMeta?.sessionTurnDiffs != next.sessionTurnDiffs
            || existingMeta?.insights != next.insights
            || existingMeta?.pendingPlanApproval != next.pendingPlanApproval
        updateStageMetadata(
            revision: next.revision,
            hostId: next.hostId,
            agent: next.agent,
            pendingPermissions: next.pendingPermissions,
            pendingQuestions: next.pendingQuestions,
            sessionTurnDiffs: next.sessionTurnDiffs,
            insights: next.insights,
            latestSeq: next.latestSeq,
            pendingPlanApproval: next.pendingPlanApproval,
            bumpMetadataVersion: existingMeta == nil || agentStructurallyChanged || auxChanged
        )

        if !hasLoadedStage { hasLoadedStage = true }
        let turnsChanged = indexMaps.applyFullOrReset(
            previousTurns: turns,
            nextTurns: next.turns,
            keyOf: \.key,
            needsLiveSubagents: Self.computeTurnNeedsLiveSubagents,
            hasInlineAgentEmbed: Self.computeTurnHasInlineAgentEmbed,
            outlineSignature: Self.outlineSignature
        )
        if turnsChanged {
            turns = next.turns
        }
        syncIndexVersions()
        if turnsChanged || turnSlots.count != turns.count {
            reconcileTurnSlotsFull()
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

        if preservePagination {
            let nextTotal = max(totalTurnCount, windowStartTurnIndex + UInt32(next.turns.count))
            if totalTurnCount != nextTotal { totalTurnCount = nextTotal }
        } else {
            let count32 = UInt32(next.turns.count)
            if totalTurnCount != count32 { totalTurnCount = count32 }
            if windowStartTurnIndex != 0 { windowStartTurnIndex = 0 }
            if hasOlderTurns { hasOlderTurns = false }
            if hasOlderHistory { hasOlderHistory = false }
        }

        let nextOldest = next.turns.first.map { Self.earliestSeq(in: $0) } ?? 0
        if oldestLoadedSeq != nextOldest { oldestLoadedSeq = nextOldest }
        if activeTurnKey != nil { activeTurnKey = nil }
        if loadError != nil { loadError = nil }
        if isHydrating { isHydrating = false }
        if isAwaitingStaleRefresh { isAwaitingStaleRefresh = false }
        if isLoadingOlderTurns { isLoadingOlderTurns = false }
    }

    internal static func earliestSeq(in turn: FfiStageTurn) -> UInt64 {
        if turn.anchorSeq > 0 {
            return turn.anchorSeq
        }
        return 0
    }

    /// Applies an incremental `FfiAgentStageDelta`, matching `OrbitStageStreamState` & Rust SSOT
    /// window-local indexing (`replaceFromTurnIndex` is already local to the current window).
    /// Mutates `self.turns` strictly in-place with `refcount == 1` on incremental tail updates.
    /// Returns `false` if window drift or out-of-range indexing requires a full reset pull.
    @discardableResult
    public func applyDelta(_ delta: FfiAgentStageDelta, isFullRead: Bool = false) -> Bool {
        guard delta.hostId == scope.hostId,
              delta.agent.map({ $0.agentId == scope.agentId }) ?? true else {
            return true
        }
        let existingMeta = stageMetadataStage
        if !isFullRead && !delta.reset, let existingMeta {
            if delta.revision < existingMeta.revision {
                needsRefresh = false
                if isAwaitingStaleRefresh { isAwaitingStaleRefresh = false }
                return true
            }
            let sameAux = (delta.auxUnchanged && delta.auxRevision == auxRevision)
                || (delta.auxRevision == auxRevision
                    && delta.pendingPermissions == existingMeta.pendingPermissions
                    && delta.pendingQuestions == existingMeta.pendingQuestions
                    && delta.sessionTurnDiffs == existingMeta.sessionTurnDiffs
                    && delta.insights == existingMeta.insights
                    && delta.pendingPlanApproval == existingMeta.pendingPlanApproval)
            let sameAgent = delta.agent == nil || delta.agent == existingMeta.agent
            let sameWindow = delta.windowStartTurnIndex == windowStartTurnIndex
                && delta.totalTurnCount == totalTurnCount
                && delta.hasOlderTurns == hasOlderTurns
                && delta.hasOlderHistory == hasOlderHistory
                && delta.activeTurnKey == activeTurnKey
                && delta.latestSeq == existingMeta.latestSeq
            if delta.revision == existingMeta.revision
                && delta.changedTurns.isEmpty
                && sameAux
                && sameAgent
                && sameWindow {
                needsRefresh = false
                if loadError != nil { loadError = nil }
                if isHydrating { isHydrating = false }
                if isAwaitingStaleRefresh { isAwaitingStaleRefresh = false }
                return true
            }
            if delta.windowStartTurnIndex != windowStartTurnIndex
                || Int(delta.replaceFromTurnIndex) > turns.count {
                // Keep `needsRefresh = true` so exhausted retry budgets never silently stay stale.
                needsRefresh = true
                return false
            }
        }
        needsRefresh = false

        let replaceFrom = Int(delta.replaceFromTurnIndex)
        let canIncremental = !isFullRead && !delta.reset && existingMeta != nil
            && replaceFrom <= turns.count

        // Reconstruct any intra-turn tail segment patch (`tailSegmentPatch`) in-place before
        // running the tail reducer so 30Hz streaming deltas on long multi-step turns avoid
        // crossing FFI with 40+ settled prefix `StepGroup`s. Fails closed (`return false`) on any
        // prefix mismatch so `pullDeltaInternal` recovers cleanly via a full snapshot pull.
        var resolvedChangedTurns = delta.changedTurns
        if let patch = delta.tailSegmentPatch {
            guard canIncremental,
                  replaceFrom + 1 == turns.count,
                  resolvedChangedTurns.count == 1,
                  turns[replaceFrom].key == patch.turnKey,
                  resolvedChangedTurns[0].key == patch.turnKey else {
                needsRefresh = true
                return false
            }
            let existingTail = turns[replaceFrom]
            let keepLive = Int(patch.keepLivePrefix)
            guard keepLive <= existingTail.liveSegments.count else {
                needsRefresh = true
                return false
            }
            var patched = resolvedChangedTurns[0]
            if patch.preserveOpeningItems {
                patched.userPrompt = existingTail.userPrompt
                patched.agentMessage = existingTail.agentMessage
            }
            if keepLive > 0 {
                var mergedLive: [FfiTurnLiveSegment] = []
                mergedLive.reserveCapacity(keepLive + patched.liveSegments.count)
                mergedLive.append(contentsOf: existingTail.liveSegments.prefix(keepLive))
                mergedLive.append(contentsOf: patched.liveSegments)
                patched.liveSegments = mergedLive
            }
            if let keepDisp32 = patch.keepDisplayPrefix {
                let keepDisp = Int(keepDisp32)
                guard let existingDisp = existingTail.displaySegments,
                      let incomingDisp = patched.displaySegments,
                      keepDisp <= existingDisp.count else {
                    needsRefresh = true
                    return false
                }
                if keepDisp > 0 {
                    var mergedDisp: [FfiTurnLiveSegment] = []
                    mergedDisp.reserveCapacity(keepDisp + incomingDisp.count)
                    mergedDisp.append(contentsOf: existingDisp.prefix(keepDisp))
                    mergedDisp.append(contentsOf: incomingDisp)
                    patched.displaySegments = mergedDisp
                }
            }
            resolvedChangedTurns[0] = patched
        }

        // Detect head-prepend that arrived via a full/reset delta (e.g., async remote
        // `FetchTimelineBefore` page or drift fallback) so scroll anchor compensation always runs.
        var detectedPrependCount = 0
        if canIncremental {
            let previousTurnCount = turns.count
            let mutation = OrbitStageStoreReducer.applyTailSliceInPlace(
                turns: &turns,
                replaceFrom: replaceFrom,
                changedTurns: resolvedChangedTurns,
                keyOf: \.key,
                areEqual: Self.turnsEqualFast
            )
            if mutation.turnsChanged {
                indexMaps.applyIncrementalTail(
                    mergedTurns: turns,
                    changedTurns: resolvedChangedTurns,
                    mutation: mutation,
                    keyOf: \.key,
                    needsLiveSubagents: Self.computeTurnNeedsLiveSubagents,
                    hasInlineAgentEmbed: Self.computeTurnHasInlineAgentEmbed,
                    outlineSignature: Self.outlineSignature
                )
                syncIndexVersions()
                reconcileTurnSlotsIncrementalTail(
                    replaceFrom: replaceFrom,
                    changedTurns: resolvedChangedTurns,
                    mutation: mutation,
                    previousCount: previousTurnCount
                )
            }
        } else {
            if existingMeta != nil, !turns.isEmpty {
                let firstKey = turns[0].key
                if !firstKey.isEmpty,
                   let shiftIndex = resolvedChangedTurns.firstIndex(where: { $0.key == firstKey }),
                   shiftIndex > 0 {
                    detectedPrependCount = shiftIndex
                } else if turns.count > 1 {
                    let secondKey = turns[1].key
                    if !secondKey.isEmpty,
                       let secondIndex = resolvedChangedTurns.firstIndex(where: { $0.key == secondKey }),
                       secondIndex > 1 {
                        detectedPrependCount = secondIndex - 1
                    }
                }
            }
            let turnsChanged = indexMaps.applyFullOrReset(
                previousTurns: turns,
                nextTurns: resolvedChangedTurns,
                keyOf: \.key,
                areEqual: Self.turnsEqualFast,
                needsLiveSubagents: Self.computeTurnNeedsLiveSubagents,
                hasInlineAgentEmbed: Self.computeTurnHasInlineAgentEmbed,
                outlineSignature: Self.outlineSignature
            )
            if turnsChanged {
                turns = resolvedChangedTurns
            }
            if existingMeta == nil || turnsChanged {
                syncIndexVersions()
            }
            if turnsChanged || turnSlots.count != turns.count {
                reconcileTurnSlotsFull()
            }
        }

        let reuseAux = canIncremental && delta.auxUnchanged && delta.auxRevision == auxRevision
        let resolvedAgent = delta.agent ?? existingMeta?.agent
        let agentStructurallyChanged = !Self.agentCardEqualsStructurally(existingMeta?.agent, resolvedAgent)
        let bumpMetadata = existingMeta == nil
            || existingMeta?.hostId != delta.hostId
            || agentStructurallyChanged
            || !reuseAux

        let permissions: [FfiTimelineItem]
        let questions: [FfiTimelineItem]
        let diffs: [FfiDiffFile]
        let nextInsights: FfiSessionInsights
        let planApproval: FfiPendingPlanApproval?

        if !bumpMetadata, stageMetadataStage != nil {
            // In-place scalar update avoids rebuilding `FfiAgentStage` and retaining aux arrays on
            // every 30Hz streaming token delta when metadata/aux is unchanged.
            stageMetadataStage?.revision = delta.revision
            stageMetadataStage?.latestSeq = delta.latestSeq
            if let incomingAgent = delta.agent {
                stageMetadataStage?.agent?.latestSeq = incomingAgent.latestSeq
                stageMetadataStage?.agent?.updatedAtRfc3339 = incomingAgent.updatedAtRfc3339
            }
            permissions = existingMeta?.pendingPermissions ?? delta.pendingPermissions
            questions = existingMeta?.pendingQuestions ?? delta.pendingQuestions
            diffs = existingMeta?.sessionTurnDiffs ?? delta.sessionTurnDiffs
            nextInsights = existingMeta?.insights ?? delta.insights
            planApproval = existingMeta?.pendingPlanApproval
        } else {
            permissions = reuseAux ? (existingMeta?.pendingPermissions ?? delta.pendingPermissions) : delta.pendingPermissions
            questions = reuseAux ? (existingMeta?.pendingQuestions ?? delta.pendingQuestions) : delta.pendingQuestions
            diffs = reuseAux ? (existingMeta?.sessionTurnDiffs ?? delta.sessionTurnDiffs) : delta.sessionTurnDiffs
            nextInsights = reuseAux ? (existingMeta?.insights ?? delta.insights) : delta.insights
            planApproval = reuseAux ? existingMeta?.pendingPlanApproval : delta.pendingPlanApproval
            updateStageMetadata(
                revision: delta.revision,
                hostId: delta.hostId,
                agent: resolvedAgent,
                pendingPermissions: permissions,
                pendingQuestions: questions,
                sessionTurnDiffs: diffs,
                insights: nextInsights,
                latestSeq: delta.latestSeq,
                pendingPlanApproval: planApproval,
                bumpMetadataVersion: true
            )
        }

        if !hasLoadedStage {
            hasLoadedStage = true
        }
        let nextHasTurns = !turns.isEmpty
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
            let auxAdvanced = (auxRevision != delta.auxRevision)
            if auxAdvanced { auxRevision = delta.auxRevision }
            if pendingPermissions != permissions { pendingPermissions = permissions }
            if pendingQuestions != questions { pendingQuestions = questions }
            if auxAdvanced {
                if !(sessionTurnDiffs.isEmpty && diffs.isEmpty) {
                    sessionTurnDiffs = diffs
                }
            } else if sessionTurnDiffs != diffs {
                sessionTurnDiffs = diffs
            }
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
            if let first = turns.first {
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
        if isHydrating && (isFullRead || delta.revision > 0 || !turns.isEmpty || delta.latestSeq > 0) {
            isHydrating = false
        }
        if isAwaitingStaleRefresh {
            isAwaitingStaleRefresh = false
        }
        return true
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
        await pullDeltaInternal(
            core: core,
            executor: executor,
            openTimeline: false,
            shouldConnectHost: false,
            turnLimit: turnLimit,
            forceFull: forceFull,
            lane: lane,
            retryBudget: retryBudget
        )
    }

    /// Atomically opens/subscribes the timeline (optionally connecting a disconnected host) and pulls
    /// the latest stage delta inside ONE off-main-thread `OrbitCoreExecutor` hop, eliminating the
    /// intermediate `@MainActor` round-trip and second `.userInteractive` queue wait on switches.
    public func openAndRefreshDelta(
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        shouldConnectHost: Bool = false,
        turnLimit: UInt32? = nil,
        forceFull: Bool = false,
        lane: OrbitCoreLane = .userInteractive,
        retryBudget: Int = 2
    ) async {
        await pullDeltaInternal(
            core: core,
            executor: executor,
            openTimeline: true,
            shouldConnectHost: shouldConnectHost,
            turnLimit: turnLimit,
            forceFull: forceFull,
            lane: lane,
            retryBudget: retryBudget
        )
    }

    private func pullDeltaInternal(
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor,
        openTimeline: Bool,
        shouldConnectHost: Bool,
        turnLimit: UInt32?,
        forceFull: Bool,
        lane: OrbitCoreLane,
        retryBudget: Int
    ) async {
        let isFull = forceFull || stageMetadataStage == nil
        let effectiveLimit = resolvedTurnLimit(explicit: turnLimit)
        let hostId = scope.hostId
        let agentId = scope.agentId

        // Coalesce overlapping cold full hydrations (e.g. `mouseDown` `.userInitiated` prewarm
        // followed ~40–90ms later by `mouseUp` `openAndRefreshDelta` `.userInteractive`) instead
        // of bumping `deltaGeneration` to discard the already-running FFI build and issuing a
        // duplicate request. Only adopt tasks running on fast lanes (`.userInteractive` /
        // `.userInitiated`) or the same lane so interactive clicks never wait behind queued `.utility` work.
        if isFull,
           !forceFull,
           let existing = inFlightFullHydration,
           existing.turnLimit == effectiveLimit,
           (existing.lane == .userInteractive || existing.lane == .userInitiated || existing.lane == lane),
           existing.tryAddWaiter() {
            deltaGeneration &+= 1
            let gen = deltaGeneration
            if stageMetadataStage == nil && !isHydrating {
                isHydrating = true
            }
            defer {
                if deltaGeneration == gen {
                    if isHydrating { isHydrating = false }
                    if isAwaitingStaleRefresh { isAwaitingStaleRefresh = false }
                }
            }
            let openTimelineTask: Task<Void, Never>? = (openTimeline && !existing.includesOpenTimeline)
                ? Task {
                    _ = await executor.runCancellable(lane: lane) {
                        if shouldConnectHost {
                            core.connectHost(hostId: hostId)
                        }
                        core.openAgentTimeline(hostId: hostId, agentId: agentId)
                    }
                }
                : nil
            let adoptedDelta = await withTaskCancellationHandler {
                await existing.task.value
            } onCancel: {
                openTimelineTask?.cancel()
                existing.releaseWaiter(cancelIfLast: true)
            }
            if !Task.isCancelled {
                existing.releaseWaiter(cancelIfLast: false)
            }
            if inFlightFullHydration === existing {
                inFlightFullHydration = nil
            }
            guard !Task.isCancelled else {
                openTimelineTask?.cancel()
                // If an adopted result already arrived for an un-superseded scope, apply it so
                // a cancelled adopter never strands the original caller's completed hydration.
                if let adoptedDelta, !hasLoadedStage, deltaGeneration == gen {
                    _ = applyDelta(adoptedDelta, isFullRead: true)
                }
                return
            }
            guard deltaGeneration == gen else {
                openTimelineTask?.cancel()
                return
            }
            if let adoptedDelta {
                _ = applyDelta(adoptedDelta, isFullRead: true)
                // Do NOT block returning (and unblocking `selectSession` derived state) on the
                // background `openAgentTimeline` subscription task once the adopted stage delta
                // has already rendered cleanly on screen.
                return
            }
            _ = await openTimelineTask?.value
        }

        deltaGeneration &+= 1
        let gen = deltaGeneration
        if stageMetadataStage == nil && !isHydrating {
            isHydrating = true
        }
        if openTimeline && needsRefresh && (!turns.isEmpty || stageMetadataStage != nil) && !isAwaitingStaleRefresh {
            isAwaitingStaleRefresh = true
        }
        defer {
            if deltaGeneration == gen {
                if isHydrating { isHydrating = false }
                if isAwaitingStaleRefresh { isAwaitingStaleRefresh = false }
            }
        }
        let capturedRevision = revision
        let capturedWindowStart = windowStartTurnIndex
        let capturedAuxRevision = auxRevision
        let capturedPrependVersion = prependCommitVersion
        let capturedTailTurnKey: String? = isFull ? nil : turns.last?.key
        let capturedTailLiveCount: UInt32? = isFull ? nil : turns.last.map { UInt32($0.liveSegments.count) }
        let capturedTailDisplayCount: UInt32? = isFull ? nil : turns.last?.displaySegments.map { UInt32($0.count) }

        let req = FfiAgentStageDeltaRequest(
            hostId: hostId,
            agentId: agentId,
            sinceRevision: isFull ? 0 : capturedRevision,
            sinceAuxRevision: (!isFull && capturedAuxRevision > 0) ? capturedAuxRevision : nil,
            turnLimit: effectiveLimit,
            sinceWindowStartTurnIndex: isFull ? nil : capturedWindowStart,
            knownTailTurnKey: capturedTailTurnKey,
            knownTailLiveSegmentCount: capturedTailLiveCount,
            knownTailDisplaySegmentCount: capturedTailDisplayCount
        )
        let fetchedDelta: FfiAgentStageDelta?
        if isFull {
            let hydrationTask = Task<FfiAgentStageDelta?, Never> {
                await executor.runCancellable(lane: lane, {
                    if openTimeline {
                        if shouldConnectHost {
                            core.connectHost(hostId: hostId)
                        }
                        core.openAgentTimeline(hostId: hostId, agentId: agentId)
                    }
                    return core.agentStageDeltaRequest(req: req)
                })
            }
            inFlightFullHydration?.cancelAll()
            let flight = InFlightFullHydration(
                turnLimit: effectiveLimit,
                lane: lane,
                includesOpenTimeline: openTimeline,
                task: hydrationTask
            )
            inFlightFullHydration = flight
            fetchedDelta = await withTaskCancellationHandler {
                await flight.task.value
            } onCancel: {
                flight.releaseWaiter(cancelIfLast: true)
            }
            if !Task.isCancelled {
                flight.releaseWaiter(cancelIfLast: false)
            }
            if inFlightFullHydration === flight {
                inFlightFullHydration = nil
            }
        } else {
            fetchedDelta = await executor.runCancellable(lane: lane, {
                if openTimeline {
                    if shouldConnectHost {
                        core.connectHost(hostId: hostId)
                    }
                    core.openAgentTimeline(hostId: hostId, agentId: agentId)
                }
                return core.agentStageDeltaRequest(req: req)
            })
        }
        guard let delta = fetchedDelta else {
            return
        }
        guard !Task.isCancelled, deltaGeneration == gen else { return }

        // Guard against concurrent `loadOlderTurns` / state mutations that occurred while awaiting FFI.
        if !isFull && (revision != capturedRevision
            || windowStartTurnIndex != capturedWindowStart
            || auxRevision != capturedAuxRevision
            || prependCommitVersion != capturedPrependVersion) {
            if retryBudget > 0 {
                await pullDeltaInternal(
                    core: core,
                    executor: executor,
                    openTimeline: false,
                    shouldConnectHost: false,
                    turnLimit: turnLimit,
                    forceFull: false,
                    lane: lane,
                    retryBudget: retryBudget - 1
                )
            }
            return
        }

        if !applyDelta(delta, isFullRead: isFull) && !isFull && retryBudget > 0 {
            await pullDeltaInternal(
                core: core,
                executor: executor,
                openTimeline: false,
                shouldConnectHost: false,
                turnLimit: turnLimit,
                forceFull: true,
                lane: lane,
                retryBudget: retryBudget - 1
            )
        }
    }
}
