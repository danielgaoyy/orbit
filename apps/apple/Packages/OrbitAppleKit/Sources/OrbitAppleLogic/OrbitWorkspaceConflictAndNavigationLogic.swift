import Foundation

// MARK: - Workspace Conflict Radar Resolution Logic

/// Order-agnostic Single Source of Truth mirroring Rust `compute_active_workspace_conflicts`
/// (`crates/orbit-protocol/src/orchestration.rs`).
public enum OrbitWorkspaceConflictLogic {
    /// Idle decay window (30 minutes) when every peer in the workspace is idle.
    public static let idleDecayMs: Int64 = 30 * 60 * 1000

    public enum EventKind: Equatable, Sendable {
        case conflictWarning
        case conflictResolved
        case boardUpdated
        case other
    }

    public struct EventInput: Equatable, Sendable {
        public let index: Int
        public let seq: UInt64
        public let kind: EventKind
        public let summary: String
        public let filePath: String?
        public let createdAtRfc3339: String

        public init(
            index: Int,
            seq: UInt64,
            kind: EventKind,
            summary: String,
            filePath: String?,
            createdAtRfc3339: String
        ) {
            self.index = index
            self.seq = seq
            self.kind = kind
            self.summary = summary
            self.filePath = filePath
            self.createdAtRfc3339 = createdAtRfc3339
        }
    }

    public static func normalizeConflictFilePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var norm = OrbitPathLogic.normalizePath(trimmed)
        while norm.hasPrefix("./") {
            norm = String(norm.dropFirst(2))
        }
        return norm
    }

    public static func conflictFilePathKey(_ raw: String, caseInsensitive: Bool = false) -> String {
        let norm = normalizeConflictFilePath(raw)
        guard !norm.isEmpty else { return "" }
        let chars = Array(norm)
        let isWindowsAbs = norm.hasPrefix("//") || (chars.count >= 2 && chars[0].isLetter && chars[1] == ":")
        return (caseInsensitive || isWindowsAbs) ? norm.lowercased() : norm
    }

    /// Returns original input indices of active, unresolved conflicts sorted newest-first (`seq` descending).
    public static func activeConflictIndices(
        from inputs: [EventInput],
        boardResetSeq: UInt64 = 0,
        nowMs: Int64? = nil,
        allPeersIdle: Bool = false
    ) -> [Int] {
        guard !inputs.isEmpty else { return [] }

        var effectiveResetSeq = boardResetSeq
        var globalResolvedSeq: UInt64 = 0
        var resolvedByPath: [String: UInt64] = [:]

        for ev in inputs {
            if ev.kind == .boardUpdated,
               ev.summary.hasPrefix("Reset Shared Board"),
               ev.seq > effectiveResetSeq {
                effectiveResetSeq = ev.seq
            }
        }

        for ev in inputs {
            guard ev.seq > effectiveResetSeq, ev.kind == .conflictResolved else { continue }
            let pathKey = ev.filePath
                .map { conflictFilePathKey($0) }
                .flatMap { $0.isEmpty ? nil : $0 }
            if let key = pathKey {
                if ev.seq > (resolvedByPath[key] ?? 0) {
                    resolvedByPath[key] = ev.seq
                }
            } else if ev.seq > globalResolvedSeq {
                globalResolvedSeq = ev.seq
            }
        }

        let cutoffSeq = max(effectiveResetSeq, globalResolvedSeq)
        let idleCutoffMs: Int64? = allPeersIdle ? nowMs.map { max(0, $0 - idleDecayMs) } : nil

        var latestByKey: [String: EventInput] = [:]
        for ev in inputs {
            guard ev.kind == .conflictWarning, ev.seq > cutoffSeq else { continue }
            if let minMs = idleCutoffMs,
               let secs = OrbitDateLogic.parseRfc3339EpochSeconds(ev.createdAtRfc3339) {
                let evMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: secs)
                if evMs < minMs { continue }
            }
            let pathKey = ev.filePath
                .map { conflictFilePathKey($0) }
                .flatMap { $0.isEmpty ? nil : $0 }
            if let key = pathKey, let resolvedSeq = resolvedByPath[key], resolvedSeq > ev.seq {
                continue
            }
            let dedupKey = pathKey ?? "__seq_\(ev.seq)"
            if let existing = latestByKey[dedupKey], existing.seq >= ev.seq {
                continue
            }
            latestByKey[dedupKey] = ev
        }

        return latestByKey.values
            .sorted { $0.seq > $1.seq }
            .map(\.index)
    }
}

// MARK: - Live Activity Anti-Flap Stability Logic

public struct OrbitLiveActivityCandidate: Equatable, Sendable {
    public let hostId: String
    public let agentId: String
    public let isSelected: Bool
    public let isForegroundRunning: Bool
    public let isAwaitingPermission: Bool
    public let hasPendingAsyncWork: Bool
    public let pendingDecisionCount: Int

    public init(
        hostId: String,
        agentId: String,
        isSelected: Bool,
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        hasPendingAsyncWork: Bool,
        pendingDecisionCount: Int
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.isSelected = isSelected
        self.isForegroundRunning = isForegroundRunning
        self.isAwaitingPermission = isAwaitingPermission
        self.hasPendingAsyncWork = hasPendingAsyncWork
        self.pendingDecisionCount = pendingDecisionCount
    }

    public var needsApproval: Bool {
        isAwaitingPermission || pendingDecisionCount > 0
    }

    public var isUrgentlyActive: Bool {
        isForegroundRunning || needsApproval
    }
}

public enum OrbitLiveActivityStabilityLogic {
    /// Hold brief `isRunning: true -> false` inter-turn / subagent-callback gaps before ending a Live Activity
    /// so iOS updates the existing Activity in-place instead of popping a fresh `"Working"` Dynamic Island banner.
    public static let graceEndSeconds: TimeInterval = 3.5

    /// Only bypass the 1s throttle for truly urgent transitions:
    /// disabling Live Activities, starting one from idle, or increasing pending approval count.
    /// Avoid bypassing on rapid `isRunning: true -> false` flickers or sibling swaps.
    public static func shouldBypassThrottle(
        prevWasActive: Bool,
        prevPendingCount: Int,
        nextIsDisabled: Bool,
        nextIsActive: Bool,
        nextPendingCount: Int
    ) -> Bool {
        if nextIsDisabled {
            return true
        }
        if !prevWasActive && nextIsActive {
            return true
        }
        if nextPendingCount > prevPendingCount {
            return true
        }
        return false
    }

    /// Picks a stable priority target for ActivityKit so concurrent subagent/peer runs do not thrash
    /// between sessions on `updatedAt` ties. Keeps tracking the currently displayed session while it
    /// remains foreground-running, awaiting approval, or holding pending async/subagent work unless
    /// another session newly requires human approval.
    public static func selectPriorityCandidate(
        selected: OrbitLiveActivityCandidate?,
        currentlyTracked: OrbitLiveActivityCandidate?,
        otherActiveCandidates: [OrbitLiveActivityCandidate]
    ) -> OrbitLiveActivityCandidate? {
        // 1. Selected session always wins if it needs approval or is actively foreground-running.
        if let selected, selected.isUrgentlyActive {
            return selected
        }
        // 2. Any session awaiting human approval takes priority if the currently tracked session does not need approval.
        if let tracked = currentlyTracked, tracked.needsApproval {
            return tracked
        }
        if let awaitingOther = otherActiveCandidates.first(where: { $0.needsApproval }) {
            return awaitingOther
        }
        // 3. Keep the currently tracked session sticky while it is still running or awaiting async/subagent work.
        if let tracked = currentlyTracked,
           tracked.isForegroundRunning || tracked.hasPendingAsyncWork {
            return tracked
        }
        // 4. Otherwise pick the first other foreground-running session.
        if let runningOther = otherActiveCandidates.first(where: { $0.isForegroundRunning }) {
            return runningOther
        }
        // 5. Fallback to settled tracked session or selected session for graceful teardown.
        return currentlyTracked ?? selected
    }
}

// MARK: - Workspace Navigation, Session Signal & Sidebar Parity Logic

/// Single-source-of-truth workspace navigation, signal priority, effective title,
/// Chrome-style adjacent-tab archive focus, and default-collapsed workspace rules
/// mirroring Desktop `apps/desktop/src/lib/workspace-navigation.ts` (`#182`, `#184`, `#186`, `#194`).
public enum OrbitWorkspaceNavigationLogic {
    /// Priority: awaitingPermission (7) > error (6) > manualUnread (5) > running (4)
    /// > timer (3) > unread (2) > worktree (1) > idle (0).
    public enum SessionSignalKind: Int, Comparable, Equatable, Sendable {
        case idle = 0
        case worktree = 1
        case unread = 2
        case timer = 3
        case running = 4
        case manualUnread = 5
        case error = 6
        case awaitingPermission = 7

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public enum SecondaryLineTone: Equatable, Sendable {
        case `default`
        case warning
        case danger
    }

    public struct SecondaryLineResult: Equatable, Sendable {
        public let text: String?
        public let tone: SecondaryLineTone

        public init(text: String?, tone: SecondaryLineTone) {
            self.text = text
            self.tone = tone
        }
    }

    private static let genericTitles: Set<String> = [
        "new conversation",
        "new session",
        "新会话",
        "新对话",
        "新しい会話",
        "新しいセッション",
    ]

    private static let genericStatusLabels: Set<String> = [
        "",
        "idle",
        "running",
        "working",
        "working…",
        "thinking",
        "thinking…",
        "ready",
        "waiting",
        "stopped",
        "closed",
        "error",
    ]

    public static func normalizeCompactText(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// True when a card represents any child subagent (local, cross-host, or label-tagged).
    public static func isSubagentCard(parentAgentId: String?, sessionTierLabel: String?) -> Bool {
        if let parent = parentAgentId?.trimmingCharacters(in: .whitespacesAndNewlines), !parent.isEmpty {
            return true
        }
        return sessionTierLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "subagent"
    }

    public static func resolveSessionSignal(
        isAwaitingPermission: Bool,
        statusLabel: String,
        attentionLabel: String?,
        isForegroundRunning: Bool,
        isAsyncWorkRunning: Bool,
        isTimerWaiting: Bool,
        isUnread: Bool,
        isWorktree: Bool
    ) -> SessionSignalKind {
        if isAwaitingPermission { return .awaitingPermission }
        if statusLabel == "Error" || attentionLabel == "error" { return .error }
        if isUnread && attentionLabel == "manual_unread" { return .manualUnread }
        if isForegroundRunning || isAsyncWorkRunning { return .running }
        if isTimerWaiting { return .timer }
        if isUnread { return .unread }
        if isWorktree { return .worktree }
        return .idle
    }

    /// Matches Desktop `resolveEffectiveSessionTitle`: semantic title first, then non-generic `@handle`,
    /// never exposing generic harness handles (`@claude`, `@codex`, `@agy`, `@peer_1`) as primary titles.
    public static func resolveEffectiveSessionTitle(
        title: String?,
        handle: String?,
        fallback: String = "New Conversation"
    ) -> String {
        let cleanTitle = normalizeCompactText(title)
        if !cleanTitle.isEmpty {
            return cleanTitle
        }
        let rawHandle = normalizeCompactText(handle)
        let strippedHandle = String(rawHandle.drop(while: { $0 == "@" }))
        if !strippedHandle.isEmpty && !OrbitAgentLogic.isGenericHarnessHandle(strippedHandle) {
            return "@\(strippedHandle)"
        }
        return fallback
    }

    public static func resolveSessionSecondaryLine(
        effectiveTitle: String,
        taskSummary: String?,
        statusLabel: String,
        worktreeBranch: String?,
        signal: SessionSignalKind,
        pendingPermissionTitle: String? = nil,
        waitingApprovalLabel: String,
        runningFallbackLabel: String,
        errorFallbackLabel: String,
        timerFallbackLabel: String,
        remoteHostName: String? = nil
    ) -> SecondaryLineResult {
        let normTitle = normalizeCompactText(effectiveTitle).lowercased()
        let rawSummary = normalizeCompactText(taskSummary)
        let summaryDistinct = !rawSummary.isEmpty
            && rawSummary.lowercased() != normTitle
            && !normTitle.contains(rawSummary.lowercased())

        if signal == .awaitingPermission {
            let permText = normalizeCompactText(pendingPermissionTitle)
            return SecondaryLineResult(
                text: permText.isEmpty ? waitingApprovalLabel : "\(waitingApprovalLabel): \(permText)",
                tone: .warning
            )
        }
        if signal == .error {
            return SecondaryLineResult(
                text: summaryDistinct ? rawSummary : errorFallbackLabel,
                tone: .danger
            )
        }
        if signal == .running {
            let rawStatus = normalizeCompactText(statusLabel)
            if !rawStatus.isEmpty && !genericStatusLabels.contains(rawStatus.lowercased()) {
                return SecondaryLineResult(text: rawStatus, tone: .default)
            }
            if summaryDistinct {
                return SecondaryLineResult(text: rawSummary, tone: .default)
            }
            return SecondaryLineResult(text: runningFallbackLabel, tone: .default)
        }
        if summaryDistinct {
            return SecondaryLineResult(text: rawSummary, tone: .default)
        }
        if signal == .timer {
            return SecondaryLineResult(text: timerFallbackLabel, tone: .default)
        }
        let branch = normalizeCompactText(worktreeBranch)
        let host = normalizeCompactText(remoteHostName)
        if !branch.isEmpty && !host.isEmpty {
            return SecondaryLineResult(text: "\(branch) · \(host)", tone: .default)
        }
        if !branch.isEmpty {
            return SecondaryLineResult(text: branch, tone: .default)
        }
        if !host.isEmpty {
            return SecondaryLineResult(text: host, tone: .default)
        }
        return SecondaryLineResult(text: nil, tone: .default)
    }

    /// Picks which member to enter when tapping a collapsed curated workspace row or switching
    /// to another workspace:
    /// 1. Already-active member if in this workspace
    /// 2. Last-visited member in this workspace if still present
    /// 3. First member needing attention (approval / error) if any
    /// 4. First member in canonical order
    public static func resolveWorkspaceEntryAgentId(
        memberIds: [String],
        lastVisitedId: String?,
        activeAgentId: String?,
        signalsByAgentId: [String: SessionSignalKind] = [:]
    ) -> String? {
        guard !memberIds.isEmpty else { return nil }
        if let active = activeAgentId, memberIds.contains(active) {
            return active
        }
        if let visited = lastVisitedId, memberIds.contains(visited) {
            return visited
        }
        if let urgent = memberIds.first(where: {
            let sig = signalsByAgentId[$0] ?? .idle
            return sig == .awaitingPermission || sig == .error
        }) {
            return urgent
        }
        return memberIds.first
    }

    /// Chrome-style adjacent-tab focus when closing/archiving a workspace member (`#186`).
    /// Returns the next member to focus if the closed tab was active (next neighbor, else previous),
    /// or `nil` if closing a background tab or the last remaining tab.
    public static func resolveNextWorkspaceMemberAfterArchive(
        orderedMemberIds: [String],
        archivedAgentId: String,
        selectedAgentId: String?
    ) -> String? {
        guard selectedAgentId == archivedAgentId,
              let idx = orderedMemberIds.firstIndex(of: archivedAgentId) else {
            return nil
        }
        if idx + 1 < orderedMemberIds.count {
            return orderedMemberIds[idx + 1]
        }
        if idx > 0 {
            return orderedMemberIds[idx - 1]
        }
        return nil
    }

    /// Desktop `#182` parity: curated workspaces default to collapsed single rows.
    /// Inline expansion is opt-in (`expandedWorkspaceIds`), or auto-expanded during search / activeUnread filter.
    public static func isWorkspaceInlineExpanded(
        workspaceId: String,
        expandedWorkspaceIds: Set<String>,
        isSearching: Bool,
        isActiveUnreadFilter: Bool,
        serverIsCollapsed: Bool
    ) -> Bool {
        if isSearching { return true }
        if isActiveUnreadFilter && !serverIsCollapsed { return true }
        return expandedWorkspaceIds.contains(workspaceId)
    }

    public static func soleMemberSubtitle(
        workspaceTitle: String,
        soleMemberTitle: String?
    ) -> String? {
        guard let member = soleMemberTitle else { return nil }
        let cleanMember = normalizeCompactText(member)
        let cleanWs = normalizeCompactText(workspaceTitle)
        guard !cleanMember.isEmpty,
              !genericTitles.contains(cleanMember.lowercased()),
              cleanMember.lowercased() != cleanWs.lowercased() else {
            return nil
        }
        return cleanMember
    }
}

public enum OrbitPlanShelfStepStatus: String, Equatable, Sendable {
    case pending
    case inProgress = "in_progress"
    case completed
    case skipped
    case failed
}

public struct OrbitPlanShelfStepInput: Equatable, Sendable {
    public let id: String
    public let status: OrbitPlanShelfStepStatus
    public let updatedSeq: UInt64

    public init(id: String, status: OrbitPlanShelfStepStatus, updatedSeq: UInt64) {
        self.id = id
        self.status = status
        self.updatedSeq = updatedSeq
    }
}

public struct OrbitPlanShelfEvaluation: Equatable, Sendable {
    public let visible: Bool
    public let done: Int
    public let skipped: Int
    public let total: Int
    public let allSettled: Bool
    public let hasFailed: Bool
    public let hasRunning: Bool
    public let canDismiss: Bool
    public let isFromPreviousTurn: Bool
    public let versionKey: String
}

public enum OrbitPlanShelfLogic {
    public static func evaluate(
        steps: [OrbitPlanShelfStepInput],
        latestTurnAnchorSeq: UInt64?,
        isTurnBusy: Bool,
        dismissedVersionKey: String?,
        observedLiveInSession: Bool
    ) -> OrbitPlanShelfEvaluation {
        let total = steps.count
        guard total > 0 else {
            return OrbitPlanShelfEvaluation(
                visible: false,
                done: 0,
                skipped: 0,
                total: 0,
                allSettled: false,
                hasFailed: false,
                hasRunning: false,
                canDismiss: true,
                isFromPreviousTurn: false,
                versionKey: ""
            )
        }

        var completed = 0
        var skipped = 0
        var hasFailed = false
        var hasInProgress = false
        var latestSeq = steps[0].updatedSeq
        var keyParts: [String] = []
        keyParts.reserveCapacity(total)

        for step in steps {
            if step.updatedSeq > latestSeq {
                latestSeq = step.updatedSeq
            }
            switch step.status {
            case .completed:
                completed += 1
            case .skipped:
                skipped += 1
            case .failed:
                hasFailed = true
            case .inProgress:
                hasInProgress = true
            case .pending:
                break
            }
            keyParts.append("\(step.id):\(step.status.rawValue):\(step.updatedSeq)")
        }

        let done = completed + skipped
        let allSettled = done == total
        let isFromPreviousTurn: Bool
        if let anchor = latestTurnAnchorSeq {
            isFromPreviousTurn = anchor == 0 ? latestSeq > 0 : latestSeq < anchor
        } else {
            isFromPreviousTurn = false
        }
        let canDismiss = allSettled || !isTurnBusy || isFromPreviousTurn
        let versionKey = keyParts.joined(separator: "|")
        // Match Antigravity's per-request checklist lifecycle: any previous-turn plan
        // (settled or unfinished) retires on the next turn, and cold-opening an already
        // stopped historical session stays hidden until observed live.
        let retiredByNextTurn = isFromPreviousTurn
        let historicalColdHidden = !isTurnBusy && !observedLiveInSession
        let keptDismissed =
            (dismissedVersionKey?.isEmpty == false)
            && dismissedVersionKey == versionKey
            && (canDismiss || allSettled)
        let visible = !retiredByNextTurn && !historicalColdHidden && !keptDismissed
        let hasRunning = hasInProgress && isTurnBusy && !isFromPreviousTurn

        return OrbitPlanShelfEvaluation(
            visible: visible,
            done: done,
            skipped: skipped,
            total: total,
            allSettled: allSettled,
            hasFailed: hasFailed,
            hasRunning: hasRunning,
            canDismiss: canDismiss,
            isFromPreviousTurn: isFromPreviousTurn,
            versionKey: versionKey
        )
    }
}
