import Foundation
import os
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Native macOS Stage Overview Logic (1:1 Tauri Parity, Pure & Testable)

/// Collapsible section identifiers inside the right-side Stage Overview panel.
public enum OrbitOverviewSectionID: String, CaseIterable, Hashable, Sendable {
    case subagents
    case goals
    case tasks
    case pullRequests = "pull_requests"
    case artifacts
    case links
    case sideQuestions = "side_questions"
    case touchedFiles = "touched_files"

    /// Matches Tauri default (`overviewCollapsedSections`): only `touched_files` starts collapsed.
    public static let defaultCollapsed: Set<OrbitOverviewSectionID> = [.touchedFiles]
}

/// Reason-accurate live indicator for the Overview toolbar toggle when the panel is hidden.
public enum OrbitOverviewIndicatorTone: Equatable, Hashable, Sendable {
    case none
    case approval
    case running
    case goal
}

/// Layout geometry & docking resolution for the Stage Overview panel.
public struct OrbitOverviewDockLayout: Equatable, Sendable {
    public let canDock: Bool
    public let isVisible: Bool
    public let isDocked: Bool
    public let reserveWidth: CGFloat
    public let maxHeight: CGFloat

    public init(
        canDock: Bool,
        isVisible: Bool,
        isDocked: Bool,
        reserveWidth: CGFloat,
        maxHeight: CGFloat
    ) {
        self.canDock = canDock
        self.isVisible = isVisible
        self.isDocked = isDocked
        self.reserveWidth = reserveWidth
        self.maxHeight = maxHeight
    }
}

/// Aggregated subagent entry displayed inside the Overview panel's Live Runtime tier.
public struct OrbitOverviewSubagentItem: Identifiable, Equatable, Hashable, Sendable {
    public enum Status: Equatable, Hashable, Sendable {
        case running
        case awaitingPermission
        case completed
        case failed
        case denied
        case idle
    }

    public let id: String
    public let hostId: String
    public let hostName: String?
    public let childAgentId: String?
    public let title: String
    public let role: String
    public let provider: FfiProviderKind?
    public let model: String?
    public let status: Status
    public let isManaged: Bool
    public let updatedAtMs: Int64
    public let parentAgentId: String?
    public let parentHostId: String?
    public let depth: Int
    public let lineage: [OrbitSubagentLineageStep]
    public let avatarSlug: String?
    public let providerSubagentId: String?
    public let rawEntryId: String
    public let logPath: String?

    public init(
        id: String,
        hostId: String,
        hostName: String?,
        childAgentId: String?,
        title: String,
        role: String,
        provider: FfiProviderKind?,
        model: String?,
        status: Status,
        isManaged: Bool,
        updatedAtMs: Int64,
        parentAgentId: String? = nil,
        parentHostId: String? = nil,
        depth: Int = 1,
        lineage: [OrbitSubagentLineageStep] = [],
        avatarSlug: String? = nil,
        providerSubagentId: String? = nil,
        rawEntryId: String = "",
        logPath: String? = nil
    ) {
        self.id = id
        self.hostId = hostId
        self.hostName = hostName
        self.childAgentId = childAgentId
        self.title = title
        self.role = role
        self.provider = provider
        self.model = model
        self.status = status
        self.isManaged = isManaged
        self.updatedAtMs = updatedAtMs
        self.parentAgentId = parentAgentId
        self.parentHostId = parentHostId
        self.depth = max(1, min(OrbitSubagentTreeLogic.maxLineageDepth, depth))
        self.lineage = lineage
        self.avatarSlug = avatarSlug
        self.providerSubagentId = providerSubagentId
        self.rawEntryId = rawEntryId.isEmpty ? id : rawEntryId
        self.logPath = logPath
    }

    public var isActive: Bool {
        status == .running || status == .awaitingPermission
    }

    public var isSettled: Bool {
        !isActive
    }

    /// Excludes volatile `updatedAtMs` so subagent streaming ticks never invalidate settled historical turns.
    public static func == (lhs: OrbitOverviewSubagentItem, rhs: OrbitOverviewSubagentItem) -> Bool {
        lhs.id == rhs.id
            && lhs.hostId == rhs.hostId
            && lhs.hostName == rhs.hostName
            && lhs.childAgentId == rhs.childAgentId
            && lhs.title == rhs.title
            && lhs.role == rhs.role
            && lhs.provider == rhs.provider
            && lhs.model == rhs.model
            && lhs.status == rhs.status
            && lhs.isManaged == rhs.isManaged
            && lhs.parentAgentId == rhs.parentAgentId
            && lhs.parentHostId == rhs.parentHostId
            && lhs.depth == rhs.depth
            && lhs.lineage == rhs.lineage
            && lhs.avatarSlug == rhs.avatarSlug
            && lhs.providerSubagentId == rhs.providerSubagentId
            && lhs.rawEntryId == rhs.rawEntryId
            && lhs.logPath == rhs.logPath
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(hostId)
        hasher.combine(hostName)
        hasher.combine(childAgentId)
        hasher.combine(title)
        hasher.combine(role)
        hasher.combine(provider)
        hasher.combine(model)
        hasher.combine(status)
        hasher.combine(isManaged)
        hasher.combine(parentAgentId)
        hasher.combine(parentHostId)
        hasher.combine(depth)
        hasher.combine(lineage)
        hasher.combine(avatarSlug)
        hasher.combine(providerSubagentId)
        hasher.combine(rawEntryId)
        hasher.combine(logPath)
    }

    /// Canonical seed matching Tauri Desktop `session-selectors.ts` (`childAgentId || providerSubagentId || callId || key`).
    public var avatarSeed: String {
        if let child = childAgentId, !child.isEmpty { return child }
        if let providerSub = providerSubagentId, !providerSub.isEmpty { return providerSub }
        if !rawEntryId.isEmpty { return rawEntryId }
        return id
    }

    public var avatarStatus: OrbitSubagentAvatarStatus {
        switch status {
        case .running: return .running
        case .awaitingPermission: return .awaitingPermission
        case .completed: return .completed
        case .failed: return .failed
        case .denied: return .canceled
        case .idle: return .idle
        }
    }
}

/// Aggregate diff statistics for the Overview panel's Modified / Touched Files section.
public struct OrbitOverviewTouchedFilesAggregate: Equatable, Sendable {
    public let fileCount: Int
    public let modifiedCount: Int
    public let additions: Int
    public let deletions: Int

    public init(fileCount: Int, modifiedCount: Int, additions: Int, deletions: Int) {
        self.fileCount = fileCount
        self.modifiedCount = modifiedCount
        self.additions = additions
        self.deletions = deletions
    }
}

/// Rich Stage Activity Wave model linking directly to the highest-priority Overview section.
public struct OrbitStageOverviewActivityWave: Equatable, Sendable {
    public let headline: String
    public let detail: String?
    public let hasRunningWork: Bool
    public let hasApprovalAlert: Bool
    public let primarySection: OrbitOverviewSectionID

    public init(
        headline: String,
        detail: String?,
        hasRunningWork: Bool,
        hasApprovalAlert: Bool,
        primarySection: OrbitOverviewSectionID
    ) {
        self.headline = headline
        self.detail = detail
        self.hasRunningWork = hasRunningWork
        self.hasApprovalAlert = hasApprovalAlert
        self.primarySection = primarySection
    }
}

/// Formatted touched/modified file row with minimal disambiguating directory hint.
public struct OrbitOverviewTouchedFileItem: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let displayPath: String
    public let basename: String
    public let dirHint: String?
    public let action: FfiSessionTouchedFileAction
    public let additions: UInt32
    public let deletions: UInt32
    public let lastSeq: UInt64

    public var isModified: Bool {
        action == .created || action == .edited
    }
}

/// Unified link row prioritizing localhost previews before external links.
public struct OrbitOverviewLinkItem: Identifiable, Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        case local
        case external
    }

    public var id: String { "\(kind.rawValue):\(url)" }
    public let kind: Kind
    public let url: String
    public let label: String
    public let host: String
}

/// Compact Review diff stat summary for the Overview Quick Bar.
public struct OrbitOverviewReviewSummary: Equatable, Sendable {
    public let fileCount: Int
    public let additions: Int
    public let deletions: Int
}

public enum OrbitMacStageOverviewLogic {
    // Exact Tauri `workspace-layout.ts` & `stage-overview-panel.tsx` geometry constants.
    public static let panelWidth: CGFloat = 304
    public static let rightInset: CGFloat = 16
    public static let dockReserveWidth: CGFloat = 320 // panelWidth (304) + rightInset (16)
    public static let dockMinStageWidth: CGFloat = 996
    public static let dockEnterStageWidth: CGFloat = 1036
    public static let maxPanelHeight: CGFloat = 640
    public static let minPanelHeight: CGFloat = 160
    public static let defaultVisibleTouchedFiles: Int = 8
    public static let defaultVisibleListItems: Int = 3

    /// Resolves whether the Overview panel can dock beside the `740pt` reading column
    /// (with 40pt hysteresis matching Tauri to eliminate border oscillation during window resize),
    /// whether it should be visible, and how much trailing reading-lane width to reserve.
    public static func resolveDockLayout(
        stageWidth: CGFloat,
        stageHeight: CGFloat,
        topInset: CGFloat,
        wasDocked: Bool,
        isDesktopOpenPref: Bool,
        isPopoverOpen: Bool,
        hasActiveConversation: Bool
    ) -> OrbitOverviewDockLayout {
        let canDock = wasDocked
            ? stageWidth >= dockMinStageWidth
            : stageWidth >= dockEnterStageWidth
        let availableHeight = max(minPanelHeight, stageHeight - topInset - 16)
        let maxHeight = min(maxPanelHeight, availableHeight)

        guard hasActiveConversation else {
            return OrbitOverviewDockLayout(
                canDock: canDock,
                isVisible: false,
                isDocked: false,
                reserveWidth: 0,
                maxHeight: maxHeight
            )
        }

        if canDock {
            let visible = isDesktopOpenPref
            return OrbitOverviewDockLayout(
                canDock: true,
                isVisible: visible,
                isDocked: visible,
                reserveWidth: visible ? dockReserveWidth : 0,
                maxHeight: maxHeight
            )
        } else {
            return OrbitOverviewDockLayout(
                canDock: false,
                isVisible: isPopoverOpen,
                isDocked: false,
                reserveWidth: 0,
                maxHeight: maxHeight
            )
        }
    }

    // MARK: - Review & Terminal Quick-Bar Summaries

    public static func resolveReviewSummary(
        gitReview: FfiGitReview?,
        sessionTurnDiffs: [FfiDiffFile]
    ) -> OrbitOverviewReviewSummary {
        if let review = gitReview, review.isGitRepo {
            let changedCount = review.changedFiles.count
            let diffAdditions = review.diffFiles.reduce(0) { $0 + Int($1.additions) }
            let diffDeletions = review.diffFiles.reduce(0) { $0 + Int($1.deletions) }
            if changedCount > 0 || diffAdditions > 0 || diffDeletions > 0 {
                return OrbitOverviewReviewSummary(
                    fileCount: max(changedCount, review.diffFiles.count),
                    additions: diffAdditions,
                    deletions: diffDeletions
                )
            }
        }
        let turnAdditions = sessionTurnDiffs.reduce(0) { $0 + Int($1.additions) }
        let turnDeletions = sessionTurnDiffs.reduce(0) { $0 + Int($1.deletions) }
        return OrbitOverviewReviewSummary(
            fileCount: sessionTurnDiffs.count,
            additions: turnAdditions,
            deletions: turnDeletions
        )
    }

    public static func scopedTerminalCount(
        hostTerminals: [FfiTerminalSummary],
        cwd: String
    ) -> Int {
        let normalizedCwd = normalizePath(cwd)
        guard !normalizedCwd.isEmpty else { return hostTerminals.count }
        return hostTerminals.filter { term in
            let normTerm = normalizePath(term.cwd)
            guard !normTerm.isEmpty else { return false }
            return normTerm == normalizedCwd || normTerm.hasPrefix(normalizedCwd + "/")
        }.count
    }

    // MARK: - Live Runtime (Subagents, Active Goal, Armed Timers, Background Tasks)

    public static func activeGoal(
        for agentId: String,
        in hostDetail: FfiHostDetail?
    ) -> FfiGoalRunRecord? {
        guard let hostDetail else { return nil }
        return hostDetail.goalRuns.first { goal in
            goal.agentId == agentId && (goal.status == .running || goal.status == .verifying || goal.status == .paused)
        }
    }

    public static func armedTimers(
        for agentId: String,
        in hostDetail: FfiHostDetail?
    ) -> [FfiConditionalTimerRecord] {
        guard let hostDetail else { return [] }
        return hostDetail.conditionalTimers
            .filter { $0.agentId == agentId && $0.state == .armed }
            .sorted { $0.fireAtMs < $1.fireAtMs }
    }

    /// Canonical collision-free avatar assignment for a session's subagent roster (matches Tauri
    /// Desktop `assignSubagentCharacters`, preferring authoritative `avatarSlug` from Rust core).
    public static func assignSubagentAvatars(
        _ items: [OrbitOverviewSubagentItem]
    ) -> [String: OrbitSubagentAvatarAsset] {
        guard !items.isEmpty else { return [:] }
        let bySeed = OrbitSubagentAvatarRoster.assign(seeds: items.map(\.avatarSeed))
        var out: [String: OrbitSubagentAvatarAsset] = [:]
        out.reserveCapacity(items.count)
        for item in items {
            out[item.id] = OrbitSubagentAvatarRoster.resolve(
                slug: item.avatarSlug,
                assigned: bySeed[item.avatarSeed],
                seed: item.avatarSeed
            )
        }
        return out
    }

    /// Canonical local archive key for provider-native subagents stored in `store.ui.archivedProviderSubagentKeys`.
    public static func providerSubagentArchiveKey(
        hostId: String,
        parentAgentId: String,
        entryId: String
    ) -> String {
        "\(hostId)::\(parentAgentId)::\(entryId)"
    }

    /// In `orbit_ffi_uniffi`, Rust collapses both `SessionBackgroundTaskKind::Timer` and `::Wakeup`
    /// into `FfiSessionBackgroundTaskKind.wakeup`.
    public static func isTimerBackgroundTask(_ task: FfiSessionBackgroundTask) -> Bool {
        task.kind == .wakeup
    }

    /// True when every currently running background task is a timer/wakeup task.
    public static func hasOnlyRunningTimerTasks(_ tasks: [FfiSessionBackgroundTask]) -> Bool {
        let running = tasks.filter { $0.status == .running }
        return !running.isEmpty && running.allSatisfy(isTimerBackgroundTask)
    }

    public static func collectSubagents(
        hostId: String,
        parentAgentId: String,
        hostDetailsById: [String: FfiHostDetail],
        hostsById: [String: FfiHostCard],
        insightsSubagents: [FfiSessionSubagentEntry],
        archivedProviderSubagentKeys: Set<String> = [],
        backgroundTasks: [FfiSessionBackgroundTask] = []
    ) -> [OrbitOverviewSubagentItem] {
        var itemsByKey: [String: OrbitOverviewSubagentItem] = [:]
        var seenAgentIds: Set<String> = []
        let maxDepth = OrbitSubagentTreeLogic.maxLineageDepth

        let hostNamesById: [String: String] = {
            var map: [String: String] = [:]
            for (hid, detail) in hostDetailsById {
                map[hid] = hostsById[hid]?.displayName ?? detail.host.displayName
            }
            for (hid, card) in hostsById where map[hid] == nil {
                map[hid] = card.displayName
            }
            return map
        }()

        let logPathByTaskId: [String: String] = {
            var map: [String: String] = [:]
            for task in backgroundTasks {
                if let log = task.logPath?.trimmingCharacters(in: .whitespacesAndNewlines), !log.isEmpty {
                    map[task.id] = log
                }
            }
            return map
        }()

        // Build full non-archived agent link table for recursive depth-8 lineage resolution.
        var allLinks: [OrbitSubagentAgentLink] = []
        var childrenByParent: [String: [(hostId: String, agent: FfiAgentCard)]] = [:]
        for (hid, detail) in hostDetailsById {
            for agent in detail.agents where agent.archivedAtRfc3339 == nil {
                allLinks.append(
                    OrbitSubagentAgentLink(
                        hostId: hid,
                        agentId: agent.agentId,
                        title: agent.title.isEmpty ? (agent.handle ?? agent.agentId) : agent.title,
                        parentHostId: agent.parentHostId,
                        parentAgentId: agent.parentAgentId
                    )
                )
                if let pId = agent.parentAgentId, !pId.isEmpty {
                    childrenByParent[pId, default: []].append((hid, agent))
                }
            }
        }

        // 1. Recursively walk live managed child subagents across all connected hosts up to depth 8.
        var visitedManaged: Set<String> = ["\(hostId)::\(parentAgentId)"]
        var queue: [(hostId: String, agentId: String, depth: Int)] = [(hostId, parentAgentId, 0)]
        var cursor = 0
        while cursor < queue.count {
            let current = queue[cursor]
            cursor += 1
            guard current.depth < maxDepth else { continue }
            let directChildren = childrenByParent[current.agentId] ?? []
            for (childHostId, agent) in directChildren {
                if let pHost = agent.parentHostId, !pHost.isEmpty, pHost != current.hostId {
                    continue
                }
                let compositeKey = "\(childHostId)::\(agent.agentId)"
                guard visitedManaged.insert(compositeKey).inserted else { continue }
                seenAgentIds.insert(agent.agentId)
                let childDepth = current.depth + 1
                let status: OrbitOverviewSubagentItem.Status = {
                    if agent.isAwaitingPermission { return .awaitingPermission }
                    if agent.isForegroundRunning || agent.isRunning { return .running }
                    if agent.statusLabel.localizedCaseInsensitiveContains("error")
                        || agent.statusLabel.localizedCaseInsensitiveContains("fail") {
                        return .failed
                    }
                    return .completed
                }()
                let updatedMs = parseRfc3339Ms(agent.updatedAtRfc3339)
                let lineage = OrbitSubagentTreeLogic.resolveAncestorLineage(
                    hostId: childHostId,
                    agentId: agent.agentId,
                    agents: allLinks,
                    hostNames: hostNamesById
                )
                let resolvedHostName = childHostId == hostId ? nil : hostNamesById[childHostId]
                itemsByKey[compositeKey] = OrbitOverviewSubagentItem(
                    id: compositeKey,
                    hostId: childHostId,
                    hostName: resolvedHostName,
                    childAgentId: agent.agentId,
                    title: agent.title.isEmpty ? (agent.handle ?? agent.agentId) : agent.title,
                    role: agent.taskSummary ?? agent.handle ?? "",
                    provider: agent.provider,
                    model: agent.model,
                    status: status,
                    isManaged: true,
                    updatedAtMs: updatedMs,
                    parentAgentId: agent.parentAgentId,
                    parentHostId: agent.parentHostId ?? current.hostId,
                    depth: childDepth,
                    lineage: lineage,
                    avatarSlug: nil,
                    providerSubagentId: nil,
                    rawEntryId: agent.agentId,
                    logPath: logPathByTaskId[agent.agentId]
                )
                queue.append((childHostId, agent.agentId, childDepth))
            }
        }

        // 2. Insights subagents (covers provider-native subagents, enriches role/avatar/lineage metadata).
        for entry in insightsSubagents {
            let entryHostId = (entry.hostId?.isEmpty == false ? entry.hostId : nil) ?? hostId
            let convertedLineage: [OrbitSubagentLineageStep] = entry.lineage.map { step in
                OrbitSubagentLineageStep(
                    hostId: step.hostId,
                    hostName: hostNamesById[step.hostId] ?? step.hostId,
                    agentId: step.agentId,
                    title: step.title
                )
            }
            let matchedLogPath = logPathByTaskId[entry.id]
                ?? entry.providerSubagentId.flatMap { logPathByTaskId[$0] }
                ?? entry.childAgentId.flatMap { logPathByTaskId[$0] }

            if let childId = entry.childAgentId, !childId.isEmpty {
                let key = "\(entryHostId)::\(childId)"
                if let existing = itemsByKey[key] {
                    let enrichedRole = entry.role.isEmpty ? existing.role : entry.role
                    itemsByKey[key] = OrbitOverviewSubagentItem(
                        id: existing.id,
                        hostId: existing.hostId,
                        hostName: existing.hostName,
                        childAgentId: existing.childAgentId,
                        title: existing.title,
                        role: enrichedRole,
                        provider: existing.provider ?? entry.provider,
                        model: existing.model ?? entry.model,
                        status: existing.status,
                        isManaged: true,
                        updatedAtMs: max(existing.updatedAtMs, entry.updatedAtMs ?? 0),
                        parentAgentId: existing.parentAgentId ?? entry.parentAgentId,
                        parentHostId: existing.parentHostId ?? entry.parentHostId,
                        depth: existing.depth,
                        lineage: existing.lineage.isEmpty ? convertedLineage : existing.lineage,
                        avatarSlug: entry.avatarSlug ?? existing.avatarSlug,
                        providerSubagentId: entry.providerSubagentId ?? existing.providerSubagentId,
                        rawEntryId: entry.id,
                        logPath: existing.logPath ?? matchedLogPath
                    )
                    continue
                }
                if seenAgentIds.contains(childId) {
                    continue
                }
                // Check if archived on the child host; skip archived managed children.
                if let hostDetail = hostDetailsById[entryHostId],
                   hostDetail.archivedAgents.contains(where: { $0.agentId == childId }) {
                    continue
                }
            } else {
                // Skip provider-native subagents archived locally by the user.
                let archiveKey = providerSubagentArchiveKey(
                    hostId: hostId,
                    parentAgentId: parentAgentId,
                    entryId: entry.id
                )
                if archivedProviderSubagentKeys.contains(archiveKey) {
                    continue
                }
            }

            let status: OrbitOverviewSubagentItem.Status = {
                switch entry.status {
                case .running: return .running
                case .completed: return .completed
                case .failed: return .failed
                case .denied: return .denied
                }
            }()
            let title: String = {
                if !entry.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return entry.role
                }
                let preview = entry.promptPreview.trimmingCharacters(in: .whitespacesAndNewlines)
                return preview.isEmpty ? entry.id : preview
            }()
            let key = entry.childAgentId.map { "\(entryHostId)::\($0)" } ?? "native::\(entry.id)"
            let entryDepth = max(1, min(maxDepth, Int(entry.depth == 0 ? 1 : entry.depth)))
            itemsByKey[key] = OrbitOverviewSubagentItem(
                id: key,
                hostId: entryHostId,
                hostName: entryHostId == hostId ? nil : (entry.hostName ?? hostNamesById[entryHostId]),
                childAgentId: entry.childAgentId,
                title: title,
                role: entry.promptPreview,
                provider: entry.provider,
                model: entry.model,
                status: status,
                isManaged: entry.childAgentId != nil,
                updatedAtMs: entry.updatedAtMs ?? Int64(entry.lastSeq),
                parentAgentId: entry.parentAgentId,
                parentHostId: entry.parentHostId,
                depth: entryDepth,
                lineage: convertedLineage,
                avatarSlug: entry.avatarSlug,
                providerSubagentId: entry.providerSubagentId,
                rawEntryId: entry.id,
                logPath: matchedLogPath
            )
        }

        // 3. Order deterministically using shared depth-8 DFS pre-order `OrbitSubagentTreeLogic`.
        let treeNodes: [OrbitSubagentTreeNode] = itemsByKey.values.map { item in
            let treeStatus: OrbitSubagentStatusKind = {
                switch item.status {
                case .awaitingPermission: return .awaitingPermission
                case .running: return .running
                case .failed: return .failed
                case .denied: return .canceled
                case .completed, .idle: return .completed
                }
            }()
            return OrbitSubagentTreeNode(
                key: item.id,
                callId: item.rawEntryId,
                title: item.title,
                status: treeStatus,
                childHostId: item.hostId,
                childAgentId: item.childAgentId,
                parentHostId: item.parentHostId,
                parentAgentId: item.parentAgentId,
                depth: item.depth,
                sortOrder: item.updatedAtMs,
                lineage: item.lineage
            )
        }
        let orderedKeys = OrbitSubagentTreeLogic.orderSubagentTree(treeNodes).map(\.key)
        return orderedKeys.compactMap { itemsByKey[$0] }
    }

    public static func resolveIndicatorTone(
        activeGoal: FfiGoalRunRecord?,
        armedTimers: [FfiConditionalTimerRecord],
        backgroundTasks: [FfiSessionBackgroundTask],
        subagents: [OrbitOverviewSubagentItem],
        hasForegroundPendingPermission: Bool = false
    ) -> OrbitOverviewIndicatorTone {
        if hasForegroundPendingPermission
            || subagents.contains(where: { $0.status == .awaitingPermission }) {
            return .approval
        }
        if subagents.contains(where: { $0.status == .running })
            || backgroundTasks.contains(where: { $0.status == .running }) {
            return .running
        }
        if activeGoal != nil || !armedTimers.isEmpty {
            return .goal
        }
        return .none
    }

    /// Resolves the Stage Activity Wave model with full priority ordering:
    /// - Surfaces blocking subagent approvals (`awaitingPermission`) EVEN while the foreground turn runs!
    /// - Counts running subagents, running shell/timer background tasks, armed timers, and active goals.
    /// - Targets the exact `primarySection` (`subagents` > `tasks` > `goals`) for one-click Overview jump.
    public static func resolveActivityWave(
        isForegroundRunning: Bool,
        subagents: [OrbitOverviewSubagentItem],
        backgroundTasks: [FfiSessionBackgroundTask],
        armedTimers: [FfiConditionalTimerRecord],
        activeGoal: FfiGoalRunRecord?
    ) -> OrbitStageOverviewActivityWave? {
        let awaitingSubagents = subagents.filter { $0.status == .awaitingPermission }
        let runningSubagents = subagents.filter { $0.status == .running }
        let runningBgTasks = backgroundTasks.filter { $0.status == .running }
        let runningShellTasks = runningBgTasks.filter { !isTimerBackgroundTask($0) }
        let runningTimerTasks = runningBgTasks.filter(isTimerBackgroundTask)
        let totalTimerCount = armedTimers.count + runningTimerTasks.count
        let hasLiveGoal = activeGoal.map { $0.status != .paused } ?? false
        let hasPausedGoal = activeGoal?.status == .paused

        // While foreground is running, ONLY show the wave when a subagent needs urgent approval.
        if isForegroundRunning {
            guard !awaitingSubagents.isEmpty else { return nil }
            let count = awaitingSubagents.count
            let headline = count == 1
                ? OrbitL10n.tr("1 subagent needs approval")
                : OrbitL10n.fmt("%d subagents need approval", count)
            let hint = clippedHint(awaitingSubagents.first?.title)
            return OrbitStageOverviewActivityWave(
                headline: headline,
                detail: hint,
                hasRunningWork: false,
                hasApprovalAlert: true,
                primarySection: .subagents
            )
        }

        var parts: [String] = []
        if !awaitingSubagents.isEmpty {
            parts.append(
                awaitingSubagents.count == 1
                    ? OrbitL10n.tr("1 subagent needs approval")
                    : OrbitL10n.fmt("%d subagents need approval", awaitingSubagents.count)
            )
        }
        if !runningSubagents.isEmpty {
            parts.append(
                runningSubagents.count == 1
                    ? OrbitL10n.tr("1 subagent working")
                    : OrbitL10n.fmt("%d subagents working", runningSubagents.count)
            )
        }
        if !runningShellTasks.isEmpty {
            parts.append(
                runningShellTasks.count == 1
                    ? OrbitL10n.tr("1 background task running")
                    : OrbitL10n.fmt("%d background tasks running", runningShellTasks.count)
            )
        }
        if totalTimerCount > 0 {
            parts.append(
                totalTimerCount == 1
                    ? OrbitL10n.tr("1 timer armed")
                    : OrbitL10n.fmt("%d timers armed", totalTimerCount)
            )
        }
        if (hasLiveGoal || hasPausedGoal) && parts.isEmpty {
            parts.append(
                hasPausedGoal
                    ? OrbitL10n.tr("Goal paused")
                    : OrbitL10n.tr("Goal mode active")
            )
        }
        guard !parts.isEmpty else { return nil }

        let primarySection: OrbitOverviewSectionID = {
            if !awaitingSubagents.isEmpty || !runningSubagents.isEmpty {
                return .subagents
            }
            if !runningShellTasks.isEmpty {
                return .tasks
            }
            if hasLiveGoal || hasPausedGoal || !armedTimers.isEmpty {
                return .goals
            }
            if !runningTimerTasks.isEmpty {
                return .tasks
            }
            return .goals
        }()

        let secondaryHint: String? = {
            if let firstAwaiting = awaitingSubagents.first {
                return clippedHint(firstAwaiting.title)
            }
            if let firstRunning = runningSubagents.first {
                return clippedHint(firstRunning.title)
            }
            if let firstTask = runningShellTasks.first {
                return clippedHint(firstTask.title.isEmpty ? firstTask.subtitle : firstTask.title)
            }
            if let firstTimer = armedTimers.first {
                return clippedHint(firstTimer.prompt.isEmpty ? firstTimer.conditionLabel : firstTimer.prompt)
            }
            if let firstTimerTask = runningTimerTasks.first {
                return clippedHint(firstTimerTask.title.isEmpty ? firstTimerTask.subtitle : firstTimerTask.title)
            }
            if let goal = activeGoal {
                return clippedHint(goal.objective)
            }
            return nil
        }()

        return OrbitStageOverviewActivityWave(
            headline: parts.joined(separator: " · "),
            detail: secondaryHint ?? OrbitL10n.tr("Open Overview for live status"),
            hasRunningWork: !runningSubagents.isEmpty || !runningShellTasks.isEmpty || hasLiveGoal,
            hasApprovalAlert: !awaitingSubagents.isEmpty,
            primarySection: primarySection
        )
    }

    private static func clippedHint(_ raw: String?, maxLength: Int = 60) -> String? {
        guard let raw else { return nil }
        let single = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !single.isEmpty else { return nil }
        if single.count <= maxLength { return single }
        return String(single.prefix(max(1, maxLength - 1))) + "…"
    }

    // MARK: - Deliverables (Pull Requests, Artifacts & Links)

    /// Merges `insights.pullRequests` with optimistic `sessionCreatedPrs`, deduplicating by URL
    /// and `repo#number` while preserving richer titles and latest sequence numbers.
    public static func mergePullRequests(
        insightsPrs: [FfiSessionPullRequest],
        sessionCreatedPrs: [FfiSessionPullRequest]
    ) -> [FfiSessionPullRequest] {
        guard !insightsPrs.isEmpty || !sessionCreatedPrs.isEmpty else { return [] }
        var byKey: [String: FfiSessionPullRequest] = [:]
        var keyByRepoNum: [String: String] = [:]

        func absorb(_ pr: FfiSessionPullRequest) {
            let trimmedUrl = pr.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedUrl.isEmpty else { return }
            let urlKey = normalizeUrlKey(trimmedUrl)
            let repoNumKey: String? = (!pr.repo.isEmpty && pr.number > 0)
                ? "\(pr.repo.lowercased())#\(pr.number)"
                : nil
            let existingKey = byKey[urlKey] != nil
                ? urlKey
                : (repoNumKey.flatMap { keyByRepoNum[$0] } ?? urlKey)

            if let existing = byKey[existingKey] {
                let bestTitle: String? = {
                    if let t = pr.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                        return t
                    }
                    return existing.title
                }()
                let bestRepo = existing.repo.isEmpty ? pr.repo : existing.repo
                let bestNum = max(existing.number, pr.number)
                let bestSeq = max(existing.lastSeq, pr.lastSeq)
                byKey[existingKey] = FfiSessionPullRequest(
                    url: existing.url,
                    number: bestNum,
                    repo: bestRepo,
                    title: bestTitle,
                    lastSeq: bestSeq
                )
            } else {
                byKey[existingKey] = pr
            }
            if let repoNumKey {
                keyByRepoNum[repoNumKey] = existingKey
            }
        }

        for pr in insightsPrs { absorb(pr) }
        for pr in sessionCreatedPrs { absorb(pr) }

        return byKey.values.sorted { lhs, rhs in
            if lhs.lastSeq != rhs.lastSeq { return lhs.lastSeq > rhs.lastSeq }
            if lhs.number != rhs.number { return lhs.number > rhs.number }
            return lhs.url < rhs.url
        }
    }

    public static func collectArtifacts(
        hostArtifacts: [FfiArtifactSummary],
        workspaceId: String?,
        agentId: String?
    ) -> [FfiArtifactSummary] {
        guard !hostArtifacts.isEmpty else { return [] }
        let filtered = hostArtifacts.filter { item in
            if let agentId, !agentId.isEmpty {
                if let itemAgent = item.agentId, !itemAgent.isEmpty {
                    return itemAgent == agentId
                }
                return workspaceId.map { !$0.isEmpty ? item.workspaceId == $0 : true } ?? true
            }
            return workspaceId.map { !$0.isEmpty ? item.workspaceId == $0 : true } ?? true
        }
        // Schwartzian transform: parse RFC3339 timestamps once per item instead of O(N log N) inside `.sorted`.
        let keyed: [(item: FfiArtifactSummary, updatedMs: Int64)] = filtered.map { item in
            (item, parseRfc3339Ms(item.updatedAtRfc3339))
        }
        return keyed.sorted { lhs, rhs in
            if lhs.updatedMs != rhs.updatedMs { return lhs.updatedMs > rhs.updatedMs }
            return lhs.item.version > rhs.item.version
        }.map(\.item)
    }

    public static func buildLinks(
        localUrls: [String],
        externalLinks: [FfiSessionLink]
    ) -> [OrbitOverviewLinkItem] {
        var seen: Set<String> = []
        var out: [OrbitOverviewLinkItem] = []

        for raw in localUrls {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = normalizeUrlKey(trimmed)
            guard seen.insert(key).inserted else { continue }
            let (label, host) = formatLocalPreviewLabel(trimmed)
            out.append(OrbitOverviewLinkItem(kind: .local, url: trimmed, label: label, host: host))
        }

        for link in externalLinks {
            let trimmed = link.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = normalizeUrlKey(trimmed)
            guard seen.insert(key).inserted else { continue }
            let label = !link.label.isEmpty ? link.label : (!link.host.isEmpty ? link.host : trimmed)
            out.append(OrbitOverviewLinkItem(kind: .external, url: trimmed, label: label, host: link.host))
        }

        return out
    }

    // MARK: - Touched & Modified Files (with Minimal Disambiguating Dir Hints)

    public static func mergeAndFormatTouchedFiles(
        insightsFiles: [FfiSessionTouchedFile],
        sessionTurnDiffs: [FfiDiffFile]
    ) -> [OrbitOverviewTouchedFileItem] {
        var byPath: [String: FfiSessionTouchedFile] = [:]
        for file in insightsFiles {
            byPath[file.path] = file
        }
        for diff in sessionTurnDiffs {
            if var existing = byPath[diff.path] {
                if existing.action == .read {
                    existing.action = .edited
                }
                existing.additions = max(existing.additions, diff.additions)
                existing.deletions = max(existing.deletions, diff.deletions)
                byPath[diff.path] = existing
            } else {
                byPath[diff.path] = FfiSessionTouchedFile(
                    path: diff.path,
                    displayPath: diff.path,
                    action: .edited,
                    additions: diff.additions,
                    deletions: diff.deletions,
                    lastSeq: 0
                )
            }
        }

        let ordered = byPath.values.sorted { lhs, rhs in
            let lMod = lhs.action != .read
            let rMod = rhs.action != .read
            if lMod != rMod { return lMod }
            if lhs.lastSeq != rhs.lastSeq { return lhs.lastSeq > rhs.lastSeq }
            return lhs.displayPath.localizedStandardCompare(rhs.displayPath) == .orderedAscending
        }

        struct Parsed {
            let file: FfiSessionTouchedFile
            let basename: String
            let dirParts: [String]
        }

        let parsed: [Parsed] = ordered.map { file in
            let normalized = (file.displayPath.isEmpty ? file.path : file.displayPath)
                .replacingOccurrences(of: "\\", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let parts = normalized.split(separator: "/").map(String.init)
            let basename = parts.last ?? file.path
            let dirParts = parts.count > 1 ? Array(parts.dropLast()) : []
            return Parsed(file: file, basename: basename, dirParts: dirParts)
        }

        var byBasename: [String: [Parsed]] = [:]
        for item in parsed {
            byBasename[item.basename.lowercased(), default: []].append(item)
        }

        var dirHintByPath: [String: String?] = [:]
        for bucket in byBasename.values {
            if bucket.count <= 1 {
                if let only = bucket.first {
                    dirHintByPath[only.file.path] = nil
                }
                continue
            }
            for item in bucket {
                if item.dirParts.isEmpty {
                    dirHintByPath[item.file.path] = nil
                    continue
                }
                var chosen = item.dirParts.joined(separator: "/")
                for depth in 1...item.dirParts.count {
                    let candidate = item.dirParts.suffix(depth).joined(separator: "/")
                    let collides = bucket.contains { other in
                        other.file.path != item.file.path
                            && other.dirParts.suffix(depth).joined(separator: "/") == candidate
                    }
                    if !collides {
                        chosen = candidate
                        break
                    }
                }
                dirHintByPath[item.file.path] = chosen
            }
        }

        return parsed.map { item in
            OrbitOverviewTouchedFileItem(
                path: item.file.path,
                displayPath: item.file.displayPath.isEmpty ? item.file.path : item.file.displayPath,
                basename: item.basename,
                dirHint: dirHintByPath[item.file.path] ?? nil,
                action: item.file.action,
                additions: item.file.additions,
                deletions: item.file.deletions,
                lastSeq: item.file.lastSeq
            )
        }
    }

    public static func splitTouchedFiles(
        _ files: [OrbitOverviewTouchedFileItem]
    ) -> (modified: [OrbitOverviewTouchedFileItem], read: [OrbitOverviewTouchedFileItem]) {
        var modified: [OrbitOverviewTouchedFileItem] = []
        var read: [OrbitOverviewTouchedFileItem] = []
        for item in files {
            if item.isModified {
                modified.append(item)
            } else {
                read.append(item)
            }
        }
        return (modified, read)
    }

    public static func aggregateTouchedFiles(
        _ files: [OrbitOverviewTouchedFileItem]
    ) -> OrbitOverviewTouchedFilesAggregate {
        var modifiedCount = 0
        var additions = 0
        var deletions = 0
        for file in files {
            if file.isModified { modifiedCount += 1 }
            additions += Int(file.additions)
            deletions += Int(file.deletions)
        }
        return OrbitOverviewTouchedFilesAggregate(
            fileCount: files.count,
            modifiedCount: modifiedCount,
            additions: additions,
            deletions: deletions
        )
    }

    /// Normalized path comparison so touched-file active highlights match regardless of workspace prefix
    /// or leading `./` / slash conventions.
    public static func doesTouchedFileMatchOpenPath(
        filePath: String,
        openPath: String?,
        cwd: String
    ) -> Bool {
        guard let openPath, !openPath.isEmpty else { return false }
        let normFile = OrbitLinkTargetParser.normalizeWorkspacePathCandidate(filePath, cwd: cwd)
        let normOpen = OrbitLinkTargetParser.normalizeWorkspacePathCandidate(openPath, cwd: cwd)
        guard !normFile.isEmpty && !normOpen.isEmpty else { return false }
        if normFile == normOpen { return true }
        return normFile.hasSuffix("/\(normOpen)") || normOpen.hasSuffix("/\(normFile)")
    }

    // MARK: - Formatting Helpers (Live Timers, Elapsed Durations & Background Logs)

    public static func formatTimerCountdown(fireAtMs: UInt64, nowMs: Int64) -> String {
        let remainingMs = max(0, Int64(fireAtMs) - nowMs)
        let totalSecs = Int((remainingMs + 999) / 1_000)
        if totalSecs <= 0 { return "0s" }
        let hours = totalSecs / 3_600
        let mins = (totalSecs % 3_600) / 60
        let secs = totalSecs % 60
        if hours > 0 {
            return String(format: "%dh %02dm", hours, mins)
        }
        if mins > 0 {
            return String(format: "%dm %02ds", mins, secs)
        }
        return "\(secs)s"
    }

    public static func formatDurationCompact(milliseconds: Int64) -> String {
        let totalSecs = max(0, Int(milliseconds / 1_000))
        if totalSecs < 60 { return "\(totalSecs)s" }
        let mins = totalSecs / 60
        let secs = totalSecs % 60
        if mins < 60 { return secs > 0 ? "\(mins)m \(secs)s" : "\(mins)m" }
        let hours = mins / 60
        let remMins = mins % 60
        return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
    }

    public static func formatGoalDuration(seconds: UInt64) -> String {
        formatDurationCompact(milliseconds: Int64(seconds) * 1_000)
    }

    public static func computeGoalElapsedSeconds(goal: FfiGoalRunRecord, nowMs: Int64) -> UInt64 {
        let isLive = goal.status == .running || goal.status == .verifying
        guard isLive else { return goal.activeDurationSecs }
        let deltaMs = max(0, nowMs - Int64(goal.updatedAtMs))
        return goal.activeDurationSecs + UInt64(deltaMs / 1_000)
    }

    public static func cleanBackgroundOutputPreview(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let ignoredPrefixes = [
            "created at:",
            "completed at:",
            "tool is running as a background task",
            "task logs are available at:",
            "task description:",
            "log output:",
        ]
        var kept: [String] = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            if ignoredPrefixes.contains(where: { lower.hasPrefix($0) }) {
                continue
            }
            if lower.hasPrefix("<truncated ") && lower.hasSuffix(" lines>") {
                continue
            }
            kept.append(rawLine)
        }
        let joined = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    // MARK: - Private Helpers

    private static func normalizePath(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    private static func normalizeUrlKey(_ raw: String) -> String {
        var key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while key.hasSuffix("/") {
            key.removeLast()
        }
        return key
    }

    private static func formatLocalPreviewLabel(_ rawUrl: String) -> (label: String, host: String) {
        guard let url = URL(string: rawUrl), let host = url.host else {
            return (rawUrl, rawUrl)
        }
        let hostPort = url.port.map { "\(host):\($0)" } ?? host
        var cleanPath = url.path == "/" ? "" : url.path
        while cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }
        return (cleanPath.isEmpty ? hostPort : "\(hostPort)\(cleanPath)", hostPort)
    }

    private struct CachedRfc3339Formatters: @unchecked Sendable {
        let fractional: ISO8601DateFormatter
        let standard: ISO8601DateFormatter
    }

    private static let rfc3339Lock = OSAllocatedUnfairLock<CachedRfc3339Formatters>(
        initialState: {
            let frac = ISO8601DateFormatter()
            frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let std = ISO8601DateFormatter()
            std.formatOptions = [.withInternetDateTime]
            return CachedRfc3339Formatters(fractional: frac, standard: std)
        }()
    )

    private static func parseRfc3339Ms(_ rfc3339: String) -> Int64 {
        guard !rfc3339.isEmpty else { return 0 }
        return rfc3339Lock.withLock { fmt in
            if let date = fmt.fractional.date(from: rfc3339) {
                return Int64(date.timeIntervalSince1970 * 1000)
            }
            if let date = fmt.standard.date(from: rfc3339) {
                return Int64(date.timeIntervalSince1970 * 1000)
            }
            return 0
        }
    }
}
