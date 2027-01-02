import Foundation

// MARK: - Personal Agent Briefing Model (`personal-agent-briefing-model.ts`)

public enum OrbitBriefingWorkerStatus: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case awaitingPermission = "awaiting_permission"
    case running
    case failed
    case canceled
    case completed
    case idle
}

public struct OrbitBriefingWorkerRecord: Equatable, Hashable, Sendable {
    public let hostId: String
    public let agentId: String
    public let title: String
    public let state: String

    public init(hostId: String, agentId: String, title: String, state: String) {
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.state = state
    }
}

public struct OrbitBriefingMissionRecord: Equatable, Hashable, Sendable {
    public let root: OrbitBriefingWorkerRecord
    public let workers: [OrbitBriefingWorkerRecord]

    public init(root: OrbitBriefingWorkerRecord, workers: [OrbitBriefingWorkerRecord] = []) {
        self.root = root
        self.workers = workers
    }
}

public struct OrbitBriefingDecisionRecord: Equatable, Hashable, Sendable {
    public let hostId: String
    public let agentId: String
    public let dispatchedByPersonalAgent: Bool

    public init(hostId: String, agentId: String, dispatchedByPersonalAgent: Bool = true) {
        self.hostId = hostId
        self.agentId = agentId
        self.dispatchedByPersonalAgent = dispatchedByPersonalAgent
    }
}

public struct OrbitLiveBriefingAgentRecord: Equatable, Hashable, Sendable {
    public let hostId: String
    public let agentId: String
    public let statusState: String?
    public let statusSource: String?
    public let statusLabel: String
    public let isRunning: Bool
    public let isAwaitingPermission: Bool
    public let hasBackgroundTasks: Bool
    public let hasArmedTimers: Bool
    public let hasRunningSubagents: Bool
    public let hasPendingAsyncWork: Bool
    public let latestSeq: Int64
    public let isArchived: Bool

    public init(
        hostId: String,
        agentId: String,
        statusState: String? = nil,
        statusSource: String? = nil,
        statusLabel: String = "",
        isRunning: Bool = false,
        isAwaitingPermission: Bool = false,
        hasBackgroundTasks: Bool = false,
        hasArmedTimers: Bool = false,
        hasRunningSubagents: Bool = false,
        hasPendingAsyncWork: Bool = false,
        latestSeq: Int64 = 0,
        isArchived: Bool = false
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.statusState = statusState
        self.statusSource = statusSource
        self.statusLabel = statusLabel
        self.isRunning = isRunning
        self.isAwaitingPermission = isAwaitingPermission
        self.hasBackgroundTasks = hasBackgroundTasks
        self.hasArmedTimers = hasArmedTimers
        self.hasRunningSubagents = hasRunningSubagents
        self.hasPendingAsyncWork = hasPendingAsyncWork
        self.latestSeq = latestSeq
        self.isArchived = isArchived
    }
}

public struct OrbitRouterHostCapability: Equatable, Hashable, Sendable {
    public let hostId: String
    public let hostName: String
    public let online: Bool
    public let recommendedScore: Int
    public let hermesInstalled: Bool
    public let isLocal: Bool
    public let availableProviders: [String]
    public let activeRouterAgentId: String?

    public init(
        hostId: String,
        hostName: String,
        online: Bool,
        recommendedScore: Int,
        hermesInstalled: Bool,
        isLocal: Bool,
        availableProviders: [String] = [],
        activeRouterAgentId: String? = nil
    ) {
        self.hostId = hostId
        self.hostName = hostName
        self.online = online
        self.recommendedScore = recommendedScore
        self.hermesInstalled = hermesInstalled
        self.isLocal = isLocal
        self.availableProviders = availableProviders
        self.activeRouterAgentId = activeRouterAgentId
    }
}

public struct OrbitPartitionedBriefingWorker: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { key }
    public let key: String
    public let worker: OrbitBriefingWorkerRecord
    public let status: OrbitBriefingWorkerStatus
    public let indentLevel: Int
    public let parentHostId: String?
    public let lineage: String?
    public let archivable: Bool
    public let fromOtherActive: Bool

    public init(
        key: String,
        worker: OrbitBriefingWorkerRecord,
        status: OrbitBriefingWorkerStatus,
        indentLevel: Int,
        parentHostId: String?,
        lineage: String?,
        archivable: Bool,
        fromOtherActive: Bool
    ) {
        self.key = key
        self.worker = worker
        self.status = status
        self.indentLevel = indentLevel
        self.parentHostId = parentHostId
        self.lineage = lineage
        self.archivable = archivable
        self.fromOtherActive = fromOtherActive
    }
}

public struct OrbitPartitionedBriefingWorkers: Equatable, Hashable, Sendable {
    public let runningMissionWorkers: [OrbitPartitionedBriefingWorker]
    public let runningOtherWorkers: [OrbitPartitionedBriefingWorker]
    public let completedWorkers: [OrbitPartitionedBriefingWorker]
    public let archivableCompletedWorkers: [OrbitPartitionedBriefingWorker]
    public let inProgressCount: Int

    public init(
        runningMissionWorkers: [OrbitPartitionedBriefingWorker],
        runningOtherWorkers: [OrbitPartitionedBriefingWorker],
        completedWorkers: [OrbitPartitionedBriefingWorker],
        archivableCompletedWorkers: [OrbitPartitionedBriefingWorker],
        inProgressCount: Int
    ) {
        self.runningMissionWorkers = runningMissionWorkers
        self.runningOtherWorkers = runningOtherWorkers
        self.completedWorkers = completedWorkers
        self.archivableCompletedWorkers = archivableCompletedWorkers
        self.inProgressCount = inProgressCount
    }
}

public struct OrbitSinceLastVisitSummary: Equatable, Hashable, Sendable {
    public let completed: Int
    public let autoHandled: Int
    public let hasSummary: Bool

    public init(completed: Int, autoHandled: Int) {
        self.completed = completed
        self.autoHandled = autoHandled
        self.hasSummary = completed > 0 || autoHandled > 0
    }
}

public enum OrbitPersonalAgentBriefingModel {
    private static let backgroundWaitingLabelRegex = try? NSRegularExpression(
        pattern: #"^(?:waiting\b|running\s*\(.*background task|background task$)"#,
        options: [.caseInsensitive]
    )

    public static func workerKey(hostId: String, agentId: String) -> String {
        "\(hostId)::\(agentId)"
    }

    private static func isFailed(_ agent: OrbitLiveBriefingAgentRecord) -> Bool {
        if agent.statusState == "error" { return true }
        let lower = agent.statusLabel.lowercased()
        return lower.contains("error") || lower.contains("fail")
    }

    private static func isCanceled(_ agent: OrbitLiveBriefingAgentRecord) -> Bool {
        if agent.statusState == "closed" { return true }
        let lower = agent.statusLabel.lowercased()
        return lower.contains("cancel") || lower.contains("interrupt")
            || lower.contains("stopped") || lower.contains("closed")
    }

    public static func mapBriefingStateToStatus(_ state: String) -> OrbitBriefingWorkerStatus {
        switch state {
        case "awaiting": return .awaitingPermission
        case "running": return .running
        case "error": return .failed
        case "done": return .completed
        default: return .idle
        }
    }

    public static func resolveEffectiveWorkerStatus(
        worker: OrbitBriefingWorkerRecord,
        liveAgent: OrbitLiveBriefingAgentRecord?,
        hasActiveManagedChild: Bool = false
    ) -> OrbitBriefingWorkerStatus {
        guard let liveAgent else {
            return mapBriefingStateToStatus(worker.state)
        }
        if liveAgent.isAwaitingPermission || liveAgent.statusState == "awaiting_permission" {
            return .awaitingPermission
        }
        if isFailed(liveAgent) { return .failed }

        let isWakeupWaiting = liveAgent.statusState == "waiting"
            || (liveAgent.statusState == "autonomous_wakeup"
                && (liveAgent.statusSource?.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("waiting:") == true))

        let trimmedLabel = liveAgent.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let labelLooksWaiting: Bool = {
            guard let regex = backgroundWaitingLabelRegex, !trimmedLabel.isEmpty else { return false }
            let range = NSRange(trimmedLabel.startIndex..<trimmedLabel.endIndex, in: trimmedLabel)
            return regex.firstMatch(in: trimmedLabel, options: [], range: range) != nil
        }()

        let isLiveForegroundRunning =
            !liveAgent.hasBackgroundTasks
            && !isWakeupWaiting
            && (liveAgent.statusState == "initializing"
                || liveAgent.statusState == "running"
                || liveAgent.statusState == "autonomous_wakeup"
                || (liveAgent.statusState == nil && liveAgent.isRunning && !labelLooksWaiting))

        if isLiveForegroundRunning { return .running }
        if isCanceled(liveAgent) { return .canceled }

        if liveAgent.hasBackgroundTasks
            || liveAgent.hasArmedTimers
            || (isWakeupWaiting && !liveAgent.hasRunningSubagents)
            || (liveAgent.hasPendingAsyncWork && !liveAgent.hasRunningSubagents)
        {
            return .idle
        }

        if liveAgent.hasRunningSubagents && !hasActiveManagedChild && worker.state == "running" {
            return .running
        }
        if liveAgent.latestSeq > 0 || worker.state == "done" {
            return .completed
        }
        return .idle
    }

    private static func isWorkerArchivable(
        liveAgent: OrbitLiveBriefingAgentRecord?,
        status: OrbitBriefingWorkerStatus
    ) -> Bool {
        if status == .running || status == .awaitingPermission { return false }
        if liveAgent?.hasBackgroundTasks == true
            || liveAgent?.hasArmedTimers == true
            || liveAgent?.hasPendingAsyncWork == true
        {
            return false
        }
        return true
    }

    public static func partitionBriefingWorkers(
        missions: [OrbitBriefingMissionRecord],
        otherActive: [OrbitBriefingWorkerRecord],
        needsYou: [OrbitBriefingDecisionRecord],
        liveAgentsByKey: [String: OrbitLiveBriefingAgentRecord],
        archivedKeys: Set<String> = []
    ) -> OrbitPartitionedBriefingWorkers {
        let needsYouKeys = Set(needsYou.map { workerKey(hostId: $0.hostId, agentId: $0.agentId) })
        var seenKeys = Set<String>()
        var runningMission: [OrbitPartitionedBriefingWorker] = []
        var completed: [OrbitPartitionedBriefingWorker] = []

        func isArchived(_ live: OrbitLiveBriefingAgentRecord?, key: String) -> Bool {
            live?.isArchived == true || archivedKeys.contains(key)
        }

        for mission in missions {
            let childEntries = mission.workers.map { child -> (worker: OrbitBriefingWorkerRecord, key: String, live: OrbitLiveBriefingAgentRecord?, status: OrbitBriefingWorkerStatus) in
                let key = workerKey(hostId: child.hostId, agentId: child.agentId)
                let live = liveAgentsByKey[key]
                let status = resolveEffectiveWorkerStatus(worker: child, liveAgent: live, hasActiveManagedChild: false)
                return (child, key, live, status)
            }

            let hasActiveChild = childEntries.contains { $0.status == .running || $0.status == .awaitingPermission }
            let rootKey = workerKey(hostId: mission.root.hostId, agentId: mission.root.agentId)
            let rootLive = liveAgentsByKey[rootKey]
            let rootStatus = resolveEffectiveWorkerStatus(
                worker: mission.root,
                liveAgent: rootLive,
                hasActiveManagedChild: hasActiveChild
            )
            let rootArchived = isArchived(rootLive, key: rootKey)
            let rootInNeedsYou = needsYouKeys.contains(rootKey)

            var rootPlacedInRunning = false
            var rootPlacedInCompleted = false

            if seenKeys.insert(rootKey).inserted {
                if rootStatus == .running || (rootStatus == .awaitingPermission && !rootInNeedsYou) {
                    runningMission.append(
                        OrbitPartitionedBriefingWorker(
                            key: rootKey,
                            worker: mission.root,
                            status: rootStatus,
                            indentLevel: 0,
                            parentHostId: nil,
                            lineage: nil,
                            archivable: false,
                            fromOtherActive: false
                        )
                    )
                    rootPlacedInRunning = true
                } else if !rootArchived
                    && rootStatus != .awaitingPermission
                    && !(rootStatus == .failed && rootInNeedsYou)
                {
                    completed.append(
                        OrbitPartitionedBriefingWorker(
                            key: rootKey,
                            worker: mission.root,
                            status: rootStatus,
                            indentLevel: 0,
                            parentHostId: nil,
                            lineage: nil,
                            archivable: isWorkerArchivable(liveAgent: rootLive, status: rootStatus),
                            fromOtherActive: false
                        )
                    )
                    rootPlacedInCompleted = true
                }
            }

            let rootTitleTrimmed = mission.root.title.trimmingCharacters(in: .whitespacesAndNewlines)
            for child in childEntries {
                guard seenKeys.insert(child.key).inserted else { continue }
                let childArchived = isArchived(child.live, key: child.key)
                let childInNeedsYou = needsYouKeys.contains(child.key)
                let childTitleTrimmed = child.worker.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let lineage: String? = (!rootTitleTrimmed.isEmpty && rootTitleTrimmed != childTitleTrimmed)
                    ? "\(rootTitleTrimmed) → \(childTitleTrimmed)"
                    : nil

                if child.status == .running || (child.status == .awaitingPermission && !childInNeedsYou) {
                    runningMission.append(
                        OrbitPartitionedBriefingWorker(
                            key: child.key,
                            worker: child.worker,
                            status: child.status,
                            indentLevel: rootPlacedInRunning ? 1 : 0,
                            parentHostId: rootPlacedInRunning ? mission.root.hostId : nil,
                            lineage: lineage,
                            archivable: false,
                            fromOtherActive: false
                        )
                    )
                } else if !childArchived
                    && child.status != .awaitingPermission
                    && !(child.status == .failed && childInNeedsYou)
                {
                    completed.append(
                        OrbitPartitionedBriefingWorker(
                            key: child.key,
                            worker: child.worker,
                            status: child.status,
                            indentLevel: rootPlacedInCompleted ? 1 : 0,
                            parentHostId: rootPlacedInCompleted ? mission.root.hostId : nil,
                            lineage: lineage,
                            archivable: isWorkerArchivable(liveAgent: child.live, status: child.status),
                            fromOtherActive: false
                        )
                    )
                }
            }
        }

        var runningOther: [OrbitPartitionedBriefingWorker] = []
        for worker in otherActive {
            let key = workerKey(hostId: worker.hostId, agentId: worker.agentId)
            guard seenKeys.insert(key).inserted else { continue }
            let live = liveAgentsByKey[key]
            if isArchived(live, key: key) { continue }
            let status = resolveEffectiveWorkerStatus(worker: worker, liveAgent: live, hasActiveManagedChild: false)
            let inNeedsYou = needsYouKeys.contains(key)
            if status == .running || (status == .awaitingPermission && !inNeedsYou) {
                runningOther.append(
                    OrbitPartitionedBriefingWorker(
                        key: key,
                        worker: worker,
                        status: status,
                        indentLevel: 0,
                        parentHostId: nil,
                        lineage: nil,
                        archivable: false,
                        fromOtherActive: true
                    )
                )
            }
        }

        let archivableCompleted = completed.filter(\.archivable)
        return OrbitPartitionedBriefingWorkers(
            runningMissionWorkers: runningMission,
            runningOtherWorkers: runningOther,
            completedWorkers: completed,
            archivableCompletedWorkers: archivableCompleted,
            inProgressCount: runningMission.count + runningOther.count
        )
    }

    /// Selects the recommended router host: online -> highest score -> Hermes installed -> remote preferred over local -> name ASC.
    public static func selectRecommendedRouterHost(
        _ hosts: [OrbitRouterHostCapability]
    ) -> OrbitRouterHostCapability? {
        hosts.sorted { a, b in
            if a.online != b.online { return a.online }
            if a.recommendedScore != b.recommendedScore { return a.recommendedScore > b.recommendedScore }
            if a.hermesInstalled != b.hermesInstalled { return a.hermesInstalled }
            if a.isLocal != b.isLocal { return !a.isLocal }
            return a.hostName.localizedCompare(b.hostName) == .orderedAscending
        }.first
    }

    public static func computeSinceLastVisitSummary(
        coreCompleted: Int,
        coreAutoHandled: Int,
        filteredActivityTimestampsMs: [Int64],
        previousVisitMs: Int64?
    ) -> OrbitSinceLastVisitSummary {
        let activityAutoHandled: Int
        if let prev = previousVisitMs, prev > 0 {
            activityAutoHandled = filteredActivityTimestampsMs.filter { $0 > prev }.count
        } else {
            activityAutoHandled = 0
        }
        return OrbitSinceLastVisitSummary(
            completed: max(0, coreCompleted),
            autoHandled: max(max(0, coreAutoHandled), activityAutoHandled)
        )
    }

    public static func formatBriefingElapsed(timestampMs: Int64, nowMs: Int64) -> String {
        guard timestampMs > 0 else { return "" }
        let sec = max(0, (nowMs - timestampMs) / 1_000)
        if sec < 60 { return "\(sec)s" }
        let min = sec / 60
        if min < 60 { return "\(min)m" }
        let hr = min / 60
        if hr < 24 { return "\(hr)h" }
        return "\(hr / 24)d"
    }
}

// MARK: - Canonical 4-Group 16-Destination Settings Map & Trilingual Search Catalog (`settings-routes.ts`, `settings-search-catalog.ts`)

public enum OrbitSettingsNavGroupId: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case preferences
    case fleetSync = "fleet_sync"
    case agentsSafety = "agents_safety"
    case contextExtensions = "context_extensions"

    public var labelEn: String {
        switch self {
        case .preferences: return "Preferences"
        case .fleetSync: return "Fleet & Sync"
        case .agentsSafety: return "Agents & Safety"
        case .contextExtensions: return "Context & Extensions"
        }
    }

    public var labelZh: String {
        switch self {
        case .preferences: return "偏好设置"
        case .fleetSync: return "主机与同步"
        case .agentsSafety: return "Agent 与安全"
        case .contextExtensions: return "上下文与扩展"
        }
    }

    public var labelJa: String {
        switch self {
        case .preferences: return "環境設定"
        case .fleetSync: return "フリートと同期"
        case .agentsSafety: return "エージェントと安全性"
        case .contextExtensions: return "コンテキストと拡張機能"
        }
    }
}

public enum OrbitSettingsCoreSectionId: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    // Group 1: Preferences (6)
    case general
    case appearance
    case workspace
    case shortcuts
    case notifications
    case voice

    // Group 2: Fleet & Sync (2)
    case hosts
    case cloudSync = "cloud_sync"

    // Group 3: Agents & Safety (3)
    case agents
    case permissions
    case usage

    // Group 4: Context & Extensions (5)
    case context
    case mcp
    case hooks
    case extensions
    case channels

    public var group: OrbitSettingsNavGroupId {
        switch self {
        case .general, .appearance, .workspace, .shortcuts, .notifications, .voice:
            return .preferences
        case .hosts, .cloudSync:
            return .fleetSync
        case .agents, .permissions, .usage:
            return .agentsSafety
        case .context, .mcp, .hooks, .extensions, .channels:
            return .contextExtensions
        }
    }
}

public enum OrbitSettingsHostTab: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case agents
    case acp
    case router
    case permissions
    case safety
    case guardian
    case channels
    case imChannels = "im_channels"
    case skills
    case plugins
    case voice
    case mcp
    case hooks
    case lsp
    case rules
    case memory
    case instructions
    case usage
    case connection
    case dataDiagnostics = "data_diagnostics"
    case archived

    public var coreSection: OrbitSettingsCoreSectionId {
        switch self {
        case .agents, .acp, .router: return .agents
        case .permissions, .safety, .guardian: return .permissions
        case .channels, .imChannels: return .channels
        case .skills, .plugins: return .extensions
        case .voice: return .voice
        case .mcp: return .mcp
        case .hooks: return .hooks
        case .lsp: return .workspace
        case .rules, .memory, .instructions: return .context
        case .usage: return .usage
        case .connection, .dataDiagnostics, .archived: return .hosts
        }
    }
}

public struct OrbitSettingsDestination: Identifiable, Equatable, Hashable, Sendable {
    public let id: OrbitSettingsCoreSectionId
    public let group: OrbitSettingsNavGroupId
    public let labelKey: String
    public let labelEn: String
    public let labelZh: String
    public let labelJa: String

    public init(
        id: OrbitSettingsCoreSectionId,
        group: OrbitSettingsNavGroupId,
        labelKey: String,
        labelEn: String,
        labelZh: String,
        labelJa: String
    ) {
        self.id = id
        self.group = group
        self.labelKey = labelKey
        self.labelEn = labelEn
        self.labelZh = labelZh
        self.labelJa = labelJa
    }
}

public struct OrbitResolvedSettingsLocation: Equatable, Hashable, Sendable {
    public let coreSection: OrbitSettingsCoreSectionId
    public let subTab: String?
    public let hostId: String?
    public let section: String

    public init(
        coreSection: OrbitSettingsCoreSectionId,
        subTab: String?,
        hostId: String?,
        section: String
    ) {
        self.coreSection = coreSection
        self.subTab = subTab
        self.hostId = hostId
        self.section = section
    }
}

public struct OrbitSettingsSearchEntry: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let targetPage: String
    public let coreSection: OrbitSettingsCoreSectionId
    public let labelEn: String
    public let labelZh: String
    public let labelJa: String
    public let keywords: String

    public init(
        id: String,
        targetPage: String,
        coreSection: OrbitSettingsCoreSectionId,
        labelEn: String,
        labelZh: String,
        labelJa: String,
        keywords: String
    ) {
        self.id = id
        self.targetPage = targetPage
        self.coreSection = coreSection
        self.labelEn = labelEn
        self.labelZh = labelZh
        self.labelJa = labelJa
        self.keywords = keywords
    }
}

public struct OrbitSettingsSearchMatch: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { entry.id }
    public let entry: OrbitSettingsSearchEntry
    public let score: Int

    public init(entry: OrbitSettingsSearchEntry, score: Int) {
        self.entry = entry
        self.score = score
    }
}

public enum OrbitSettingsSearchCatalog {
    /// Canonical 4-group, 16-destination map (`settings-routes.ts:11-28`).
    public static let destinations: [OrbitSettingsDestination] = [
        OrbitSettingsDestination(id: .general, group: .preferences, labelKey: "settings.navGeneral", labelEn: "General", labelZh: "通用", labelJa: "一般"),
        OrbitSettingsDestination(id: .appearance, group: .preferences, labelKey: "settings.navAppearance", labelEn: "Appearance", labelZh: "外观", labelJa: "外観"),
        OrbitSettingsDestination(id: .workspace, group: .preferences, labelKey: "settings.groupGitWorktrees", labelEn: "Workspace", labelZh: "工作区", labelJa: "ワークスペース"),
        OrbitSettingsDestination(id: .shortcuts, group: .preferences, labelKey: "settings.subTabShortcuts", labelEn: "Shortcuts", labelZh: "快捷键", labelJa: "ショートカット"),
        OrbitSettingsDestination(id: .notifications, group: .preferences, labelKey: "settings.subTabNotifications", labelEn: "Notifications", labelZh: "通知", labelJa: "通知"),
        OrbitSettingsDestination(id: .voice, group: .preferences, labelKey: "settings.subTabVoice", labelEn: "Voice", labelZh: "语音", labelJa: "音声"),

        OrbitSettingsDestination(id: .hosts, group: .fleetSync, labelKey: "settings.nav4Hosts", labelEn: "Hosts", labelZh: "主机", labelJa: "ホスト"),
        OrbitSettingsDestination(id: .cloudSync, group: .fleetSync, labelKey: "settings.subTabCloudSync", labelEn: "Cloud Sync", labelZh: "云同步", labelJa: "クラウド同期"),

        OrbitSettingsDestination(id: .agents, group: .agentsSafety, labelKey: "settings.navAgents", labelEn: "Agents", labelZh: "代理", labelJa: "エージェント"),
        OrbitSettingsDestination(id: .permissions, group: .agentsSafety, labelKey: "settings.nav4Safety", labelEn: "Permissions", labelZh: "权限", labelJa: "権限"),
        OrbitSettingsDestination(id: .usage, group: .agentsSafety, labelKey: "settings.navUsage", labelEn: "Usage", labelZh: "用量", labelJa: "使用量"),

        OrbitSettingsDestination(id: .context, group: .contextExtensions, labelKey: "settings.nav4Instructions", labelEn: "Context", labelZh: "上下文", labelJa: "コンテキスト"),
        OrbitSettingsDestination(id: .mcp, group: .contextExtensions, labelKey: "settings.nav4Mcp", labelEn: "MCP", labelZh: "MCP", labelJa: "MCP"),
        OrbitSettingsDestination(id: .hooks, group: .contextExtensions, labelKey: "settings.subTabHooks", labelEn: "Hooks", labelZh: "Hooks", labelJa: "Hooks"),
        OrbitSettingsDestination(id: .extensions, group: .contextExtensions, labelKey: "settings.nav4Skills", labelEn: "Extensions", labelZh: "扩展", labelJa: "拡張機能"),
        OrbitSettingsDestination(id: .channels, group: .contextExtensions, labelKey: "settings.subTabImChannels", labelEn: "Channels", labelZh: "渠道", labelJa: "チャネル"),
    ]

    public static let legacyAliases: [String: String] = [
        "providers": "agents",
        "models_agents": "agents",
        "git_worktrees": "workspace",
        "personal_router": "router",
        "safety": "permissions",
        "context": "instructions",
        "instructions_rules": "instructions",
        "instructions_memory": "instructions",
        "extensions": "skills",
        "capabilities": "skills",
        "skills_plugins": "skills",
        "mcp_tools": "mcp",
        "notifications_sync": "notifications",
        "sync_data": "cloud_sync",
    ]

    public static func parseHostSettingsSection(_ section: String) -> (hostId: String, tab: OrbitSettingsHostTab)? {
        guard section.hasPrefix("host:") else { return nil }
        guard let lastColon = section.lastIndex(of: ":") else { return nil }
        let prefixEnd = section.index(section.startIndex, offsetBy: 5)
        guard lastColon > prefixEnd else { return nil }
        let rawTab = String(section[section.index(after: lastColon)...])
        guard let tab = OrbitSettingsHostTab(rawValue: rawTab) else { return nil }
        let hostId = String(section[prefixEnd..<lastColon])
        return (hostId: hostId, tab: tab)
    }

    public static func resolveSectionTarget(
        _ target: String?,
        defaultHostId: String?,
        fallbackSection: String = "general"
    ) -> String {
        guard let target, !target.isEmpty else { return fallbackSection }
        if let explicit = parseHostSettingsSection(target) {
            return "host:\(explicit.hostId):\(explicit.tab.rawValue)"
        }
        let page = legacyAliases[target] ?? target
        if let hostTab = OrbitSettingsHostTab(rawValue: page) {
            if let defaultHostId, !defaultHostId.isEmpty {
                return "host:\(defaultHostId):\(hostTab.rawValue)"
            }
            return hostTab.rawValue
        }
        if page == "add_host" { return page }
        if let core = OrbitSettingsCoreSectionId(rawValue: page) {
            return core.rawValue
        }
        return fallbackSection
    }

    public static func resolveActiveLocation(_ section: String) -> OrbitResolvedSettingsLocation {
        let host = parseHostSettingsSection(section)
        let page = host?.tab.rawValue ?? section
        if page == "add_host" {
            return OrbitResolvedSettingsLocation(coreSection: .hosts, subTab: page, hostId: nil, section: section)
        }
        if let hostTab = OrbitSettingsHostTab(rawValue: page) {
            return OrbitResolvedSettingsLocation(
                coreSection: hostTab.coreSection,
                subTab: hostTab.rawValue,
                hostId: host?.hostId,
                section: section
            )
        }
        let coreSection = OrbitSettingsCoreSectionId(rawValue: page) ?? .general
        let aliased = legacyAliases[coreSection.rawValue]
        let subTab = aliased.flatMap { OrbitSettingsHostTab(rawValue: $0)?.rawValue }
        return OrbitResolvedSettingsLocation(coreSection: coreSection, subTab: subTab, hostId: nil, section: section)
    }

    private static func coreSection(forTargetPage page: String) -> OrbitSettingsCoreSectionId {
        if let hostTab = OrbitSettingsHostTab(rawValue: page) {
            return hostTab.coreSection
        }
        return OrbitSettingsCoreSectionId(rawValue: page) ?? .general
    }

    private static let shortcutLabelsByKey: [String: (en: String, zh: String, ja: String)] = [
        "settings.scCommandPalette": ("Command Palette", "命令面板", "コマンドパレット"),
        "settings.scWorkspaceDirectory": ("Workspace Directory", "工作区会话目录", "ワークスペース一覧"),
        "settings.scPrevWorkspaceSession": ("Previous Session in Workspace", "上一个工作区会话", "ワークスペース内の前のセッション"),
        "settings.scNextWorkspaceSession": ("Next Session in Workspace", "下一个工作区会话", "ワークスペース内の次のセッション"),
        "settings.scFilterConversations": ("Filter Conversations", "筛选对话", "会話を絞り込む"),
        "settings.scFilterSidebar": ("Filter conversations in Sidebar", "筛选侧栏会话", "サイドバーの会話を絞り込む"),
        "settings.scSettings": ("Settings", "设置", "設定"),
        "settings.scNewConversation": ("New Conversation", "新建对话", "新しい会話"),
        "settings.scGlobalOverview": ("Open Personal Agent", "打开个人代理主页", "パーソナルエージェントホームを開く"),
        "settings.scNextApproval": ("Next Pending Approval", "下一条待审批请求", "次の承認待ちへ移動"),
        "settings.scToggleSidebar": ("Toggle Sidebar", "切换左侧边栏", "サイドバーを切り替え"),
        "settings.scToggleSidePanel": ("Toggle Right Side Panel", "切换右侧面板", "右サイドパネルを切り替え"),
        "settings.scNewSideTab": ("New Side Panel Tab", "新建右侧标签页", "新しいサイドパネルタブ"),
        "settings.scReopenClosedSideTab": ("Reopen Closed Side Panel Tab", "重新打开关闭的右侧标签页", "閉じたサイドパネルタブを再度開く"),
        "settings.scToggleOverview": ("Toggle Stage Overview", "切换会话概览", "概要パネルを切り替え"),
        "settings.scQuickOpenFile": ("Quick Open File", "快速打开文件", "ファイルを素早く開く"),
        "settings.scToggleDiff": ("Toggle Diff Review", "切换 Diff 审查", "Diff レビューを切り替え"),
        "settings.scToggleTerminal": ("Toggle Terminal", "切换终端", "ターミナルを切り替え"),
        "settings.scSideQuestion": ("Side Question (/btw)", "侧栏速问 (/btw)", "サイド質問 (/btw)"),
        "settings.scExternalEditor": ("Open in External Editor", "在外部编辑器中打开", "外部エディタで開く"),
        "settings.scCyclePermissions": ("Cycle Access Permissions", "切换访问权限", "アクセス権限を切り替え"),
        "settings.scAllow": ("Allow Request", "允许请求", "リクエストを許可"),
        "settings.scAlwaysAllow": ("Always Allow in Session", "本次会话始终允许", "このセッションで常に許可"),
        "settings.scDeny": ("Deny Request", "拒绝请求", "リクエストを拒否"),
        "settings.scPrevApproval": ("Previous pending approval", "上一个待审批项", "前の承認待ち項目"),
        "settings.scNextApprovalInQueue": ("Next pending approval in queue", "队列中下一个待审批项", "キュー内の次の承認待ち項目"),
    ]

    /// Complete trilingual row-level settings search catalog (English + zh-CN + ja + CLI aliases),
    /// strictly omitting excluded external composer footer strip items.
    public static let entries: [OrbitSettingsSearchEntry] = {
        func row(_ target: String, _ id: String, _ en: String, _ zh: String, _ ja: String, _ kw: String) -> OrbitSettingsSearchEntry {
            OrbitSettingsSearchEntry(
                id: id,
                targetPage: target,
                coreSection: coreSection(forTargetPage: target),
                labelEn: en,
                labelZh: zh,
                labelJa: ja,
                keywords: kw
            )
        }

        var list: [OrbitSettingsSearchEntry] = [
            // General
            row("general", "settings.language", "Language", "语言", "言語", "locale interface language 言語 语言 日本語 中文 english"),
            row("general", "settings.setupGuide", "Setup guide", "初始化向导", "セットアップガイド", "onboarding walkthrough first run 入门向导 セットアップ 初期設定"),
            row("general", "settings.sendWithEnter", "Send shortcut", "发送快捷键", "送信ショートカット", "send shortcut enter to send composer submit 发送快捷键 回车发送 送信ショートカット エンターキー"),
            row("general", "settings.activeTurnSendBehavior", "While agent is running", "代理运行时发送", "エージェント実行中の送信", "while agent is running queue steer follow up interrupt 排队发送 引导发送 代理运行时 ステア キュー 実行中"),
            row("general", "settings.defaultPermissionMode", "Default permission mode", "默认权限模式", "デフォルトの権限モード", "default permission mode full access accept edits auto personal agent 默认权限 完全访问 自动批准 デフォルト権限"),
            row("general", "settings.appVersion", "App version", "应用版本", "アプリのバージョン", "check for updates app desktop version 版本升级 バージョン更新"),
            row("general", "securityOps.migrationGroup", "Import from IDE / CLI", "从 IDE / CLI 导入", "IDE / CLI からインポート", "external ide migration import settings IDE 迁移 移行"),
            row("general", "securityOps.migrationSourceTitle", "External source", "外部来源", "インポート元", "migration source external ide 迁移来源 移行元"),
            row("general", "securityOps.migrationConflictTitle", "Conflict strategy", "冲突处理策略", "競合時の動作", "migration conflict strategy 冲突策略 競合"),

            // Appearance
            row("appearance", "settings.groupTheme", "Theme", "主题", "テーマ", "system light dark color scheme 主题 暗色 ダーク ライト テーマ"),
            row("appearance", "settings.windowZoom", "Window zoom", "窗口缩放", "ウィンドウズーム", "zoom scale window actual size 缩放 放大 缩小 窗口缩放 ズーム 拡大 縮小"),
            row("appearance", "settings.conversationTextSize", "Conversation text size", "对话文字大小", "会話の文字サイズ", "font size text size conversation reading prose 字号 对话文字 字体大小 文字サイズ フォントサイズ"),
            row("appearance", "settings.codeTextSize", "Code text size", "代码文字大小", "コードの文字サイズ", "code font size monospace editor diff terminal 代码字号 等宽 代码文字 コード 文字サイズ 等幅"),
            row("appearance", "settings.uiFont", "Interface font", "界面字体", "インターフェースフォント", "interface font typeface sans ui 界面字体 字体 フォント 書体"),
            row("appearance", "settings.contentFont", "Conversation font", "对话字体", "会話フォント", "conversation font typeface serif reading 对话字体 字体 衬线 会話フォント フォント"),
            row("appearance", "settings.codeFont", "Code font", "代码字体", "コードフォント", "code font monospace typeface terminal editor 代码字体 等宽 字体 コードフォント 等幅 フォント"),
            row("appearance", "settings.diffLayout", "Diff layout", "Diff 布局", "Diff レイアウト", "git code review diff layout unified split 统一 分栏 差分 並列"),
            row("appearance", "settings.stepDisplay", "Step display", "步骤展示方式", "ステップの表示", "step display coalesce exploration thinking tool steps collapse expand active 折叠步骤 展开折叠步骤 思考 工具 仅展开当前 ステップ 折りたたみ 展開"),
            row("appearance", "settings.composerFooter", "Composer stats bar", "输入框统计栏", "入力欄の統計バー", "composer footer bar telemetry stats ttft time to first token tps speed tokens cache cost 首字延迟 统计 速度 费用 缓存 开关 初回トークン 統計 速度 コスト"),

            // Workspace & LSP
            row("workspace", "settings.isolateWorktrees", "Isolate conversations in Worktrees", "在 Worktree 中隔离对话", "会話を Worktree で分離", "git isolate worktree 隔离 工作树 分離 作業ツリー"),
            row("workspace", "settings.branchPrefix", "Branch prefix", "分支前缀", "ブランチ接頭辞", "worktree branch prefix git 分支前缀 ブランチ接頭辞"),
            row("workspace", "settings.externalEditor", "External editor", "外部编辑器", "外部エディタ", "external ide vscode cursor zed 外部编辑器 エディタ"),
            row("lsp", "settings.subTabLsp", "LSP", "LSP", "LSP", "language server lsp rust-analyzer typescript diagnostics 语言服务器 言語サーバー"),

            // Shortcuts search header + all 26 shortcut rows
            row("shortcuts", "settings.searchShortcutsPlaceholder", "Search shortcuts…", "搜索快捷键…", "ショートカットを検索…", "keybindings hotkeys filter 查找快捷键 ショートカット検索"),
        ]

        for action in OrbitShortcutRegistryLogic.actions {
            let labels = shortcutLabelsByKey[action.labelKey] ?? (action.id.rawValue, action.id.rawValue, action.id.rawValue)
            list.append(
                row(
                    "shortcuts",
                    action.labelKey,
                    labels.en,
                    labels.zh,
                    labels.ja,
                    "\(action.defaultChord.canonicalString) \(action.defaultChord.macDisplayString)"
                )
            )
        }

        list.append(contentsOf: [
            // Notifications
            row("notifications", "settings.desktopNotificationPermission", "Desktop notifications", "桌面通知", "デスクトップ通知", "desktop notification permissions 系统通知 通知許可"),
            row("notifications", "settings.notifyApproval", "Approval required", "需要审批", "承認待ち", "approval notification 审批通知 承認通知"),
            row("notifications", "settings.notifyTurnComplete", "Turn completed", "轮次完成", "ターン完了", "turn complete notification 回合结束 ターン完了"),
            row("notifications", "settings.notifyAgentError", "Agent error", "代理错误", "エージェントのエラー", "agent error notification 出错通知 エラー通知"),
            row("notifications", "settings.notifyGoalFinished", "Goal finished", "目标完成", "目標の達成", "goal finished notification 目标完成 目標完了"),
            row("notifications", "settings.notificationSoundTitle", "Sound", "提示音", "サウンド", "notification sound chime 声音 音"),
            row("notifications", "settings.notifyQuietHours", "Quiet hours", "免打扰时段", "おやすみ時間", "desktop quiet hours do not disturb 免打扰 勿扰 おやすみ"),

            // Voice
            row("voice", "voice.enableTitle", "Enable voice control", "启用语音控制", "音声コントロールを有効化", "dictation speech voice control 语音听写 音声入力"),
            row("voice", "voice.microphoneTitle", "Input microphone", "输入麦克风", "入力マイク", "input microphone audio device airpods 麦克风 音频输入 マイク 入力デバイス"),
            row("voice", "voice.languageTitle", "Recognition language", "识别语言", "認識言語", "dictation language 识别语言 認識言語"),
            row("voice", "voice.autoSpeakTitle", "Auto-speak replies", "自动朗读回复", "返信を自動で読み上げ", "read aloud speak responses 朗读 音声読み上げ"),

            // Cloud Sync
            row("cloud_sync", "settings.cloudSyncTitle", "Cloud Sync", "云同步", "クラウド同期", "encrypted sync status orbit cloud 云同步状态 クラウド同期"),
            row("cloud_sync", "settings.signInGithub", "Continue with GitHub", "使用 GitHub 登录", "GitHub で続ける", "github google authentication sign in oauth 登录 ログイン"),
            row("cloud_sync", "settings.linkDeviceQr", "Link Device (QR)", "扫码关联新设备", "別デバイスをリンク", "one scan device link qr code 扫码关联 デバイスリンク"),
            row("cloud_sync", "settings.cloudAutoSync", "Auto-sync changes", "自动同步更改", "変更を自動同期", "automatic sync changes 自动同步 自動同期"),
            row("cloud_sync", "settings.cloudHeadless", "Register headless servers", "注册无界面服务器", "ヘッドレスサーバーを登録", "auto register headless server 自动注册无头服务器 ヘッドレス登録"),
            row("cloud_sync", "settings.fleetNetworkTitle", "Automatic Fleet Network", "自动 Fleet 网络", "自動 Fleet ネットワーク", "automatic fleet network 自动组网 自動ネットワーク"),
            row("cloud_sync", "settings.cloudSyncAdvancedTitle", "Advanced Security & Passphrase", "高级安全与同步口令", "高度なセキュリティとパスフレーズ", "security passphrase vault recovery 口令 暗号化パスフレーズ"),

            // Hosts & Diagnostics
            row("hosts", "settings.checkForUpdates", "Check for updates", "检查更新", "アップデートを確認", "fleet upgrade sync all daemon versions 集群升级 一括更新"),
            row("hosts", "settings.fleetConnectHost", "Connect host", "连接主机", "ホストを接続", "add connect remote host ssh pairing 连接远程主机 リモートホストを接続"),
            row("connection", "settings.mobilePairing", "Mobile pairing", "移动端配对", "モバイルペアリング", "pairing qr phone mobile device 手机配对 端末ペアリング"),
            row("connection", "settings.advancedRelayTitle", "Advanced Network & Custom Relay", "高级网络与自定义 Relay", "高度なネットワークとカスタム Relay", "advanced relay ssh cloudflare tunnel 中继 隧道 リレー トンネル"),
            row("connection", "settings.agentMesh", "Connected hosts mesh", "已连接主机网络", "接続済みホストのメッシュ", "connected hosts mesh peer network 主机互联 ピアメッシュ"),
            row("connection", "settings.fleetRemoveHost", "Remove host", "移除主机", "ホストを削除", "forget remove disconnect host 移除主机 ホスト削除"),
            row("data_diagnostics", "securityOps.diagTitle", "Export diagnostic bundle", "导出诊断包", "診断バンドルをエクスポート", "export diagnostic bundle troubleshooting logs 导出诊断包 診断ログ"),
            row("archived", "dataOps.archive", "Archived threads", "已归档会话", "アーカイブした会話", "restore archived threads delete 归档 对话恢复 アーカイブ 復元"),

            // Agents & Router
            row("agents", "settings.agentInstalledClis", "Installed CLIs", "已安装的 CLI", "インストール済み CLI", "agent cli harness update upgrade models refresh provider installed 已安装 一键更新 升级 模型刷新 CLI 更新 一覧"),
            row("agents", "settings.agentMcpInjector", "Built-in Orbit MCP orchestrator", "内置 Orbit MCP 编排器", "組み込み Orbit MCP オーケストレーター", "built in orbit mcp orchestration 内置编排 オーケストレーション"),
            row("agents", "settings.agentKeepAwake", "Keep awake", "防止休眠", "スリープを防止", "keep awake prevent sleep 保持唤醒 スリープ抑止"),
            row("agents", "settings.agentIdleCleanup", "Idle cleanup", "空闲清理", "アイドル時のクリーンアップ", "idle runtime cleanup timeout 空闲清理 アイドルクリーンアップ"),
            row("agents", "settings.agentAutoResume", "Auto-resume", "自动恢复", "自動再開", "auto resume daemon startup 自动恢复 自動再開"),
            row("agents", "settings.orchestratorModel", "Orchestrator Model", "规划模型", "オーケストレーターモデル", "orchestrator planner model architecture review routing recommended pull latest subagent 规划模型 编排 模型路由 推荐配置 拉取最新 子代理 オーケストレーター モデル 推奨"),
            row("agents", "settings.executorModel", "Executor Model", "执行模型", "エグゼキューターモデル", "executor model coding debug verification routing 执行模型 编程 调试 エグゼキューター モデル"),
            row("agents", "settings.agentProfiles", "Agent profiles", "Agent 配置档", "エージェントプロファイル", "agent profiles presets 配置档 プロファイル"),
            row("router", "settings.personalAgentChooseHost", "Choose Host (Multi-Host Fleet)", "选择托管主机（多主机 Fleet）", "ホストを選択（マルチホスト Fleet）", "personal agent router hermes host selection 个人代理 主机选择 ホスト選択"),
            row("router", "settings.hermesSource", "Hermes sign-in", "Hermes 登录方式", "Hermes のログイン方法", "Hermes sign in provider models OAuth API key 登录方式 模型 服务商 ログイン モデル"),
            row("router", "settings.personalAgentEngineLabel", "Engine", "运行引擎", "エンジン", "personal router engine hermes 引擎 エンジン"),
            row("router", "settings.personalAgentAdvancedOptions", "Advanced options & external Hermes bridge", "高级选项与外部 Hermes 桥接", "詳細設定と外部 Hermes ブリッジ", "personal router webhook bridge guardian 高级选项 詳細設定"),

            // Safety / Guardian / Permissions
            row("guardian", "guardian.groupPolicy", "Policy", "策略", "ポリシー", "guardian policy permissions approval 审批策略 ガーディアン ポリシー"),
            row("guardian", "guardian.enableTitle", "Enable Guardian Auto-Approval", "启用 Guardian 自动审批", "Guardian 自動承認を有効化", "enable guardian auto approval 自动审批 自動承認"),
            row("guardian", "guardian.thresholdTitle", "Auto-approve threshold", "自动放行风险上限", "自動承認の上限リスク", "auto approve threshold risk 审批阈值 承認しきい値"),
            row("guardian", "guardian.readOnlyTitle", "Read-only workspace tools", "工作区只读工具", "ワークスペース読み取り専用ツール", "read only workspace tools 只读工具 読み取り専用"),
            row("guardian", "guardian.workspaceTestsTitle", "Workspace build, lint & test commands", "工作区构建、检查与测试命令", "ワークスペースのビルド・Lint・テストコマンド", "workspace build lint test commands 构建测试 ビルドテスト"),
            row("guardian", "guardian.tier2Title", "Secondary review for Medium risk", "中风险二级审查", "Medium リスクの二次レビュー", "secondary review medium risk 中风险复核 中リスク再審査"),
            row("guardian", "guardian.groupCustomRules", "Custom Rules", "自定义规则", "カスタムルール", "trusted prefixes blocked patterns 自定义规则 カスタムルール"),
            row("guardian", "guardian.groupRecentDecisions", "Recent Decisions", "近期判定记录", "最近の判定履歴", "guardian decisions history 审批历史 最近の判定"),
            row("guardian", "permissionRules.sectionTitle", "Permission Rules", "权限规则", "権限ルール", "tool permission rules allow deny 工具权限 允许 拒绝 ツール権限"),
            row("guardian", "securityOps.sandboxModeTitle", "Sandbox policy", "沙箱策略", "サンドボックスポリシー", "os sandbox mode isolation 沙箱策略 サンドボックス"),
            row("guardian", "securityOps.auditChainTitle", "Cryptographic audit log", "加密审计日志", "暗号化監査ログ", "verify export cryptographic audit chain 审计链验证 監査ログ"),

            // Usage & Quotas
            row("usage", "usage.dailyUsage", "Daily usage", "每日用量", "日別使用量", "7d 30d costs tokens chart activity 用量图表 トークン使用量"),
            row("usage", "usage.quotas", "Subscription quotas & burn pace", "订阅配额与消耗速度", "サブスクリプションのクォータと消費ペース", "quota capacity burn pace forecast depletion 额度 消耗预测 割当 予測"),
            row("usage", "usage.hermesAccounts", "Hermes sign-in & credentials", "Hermes 登录与凭据", "Hermes ログインと認証情報", "hermes sign in login oauth api key credentials accounts switch 登录 凭据 切换账号 ログイン 認証"),

            // Context (Instructions, Rules, Memory)
            row("instructions", "settings.subTabInstructions", "Instructions", "项目指令", "指示", "AGENTS.md CLAUDE.md instruction files 规则文件 指示ファイル"),
            row("instructions", "context.workspace", "Workspace", "工作区", "ワークスペース", "instructions workspace project cwd 项目选择 ワークスペース選択"),
            row("instructions", "context.copyMerged", "Copy merged", "复制合并指令", "統合した指示をコピー", "copy merged instructions 复制合并指令 統合した指示をコピー"),
            row("rules", "settings.subTabRules", "Rules", "规则", "ルール", ".orbit/rules path rules glob .cursor/rules 路径规则 パスルール"),
            row("rules", "context.ruleBudget", "Always-active token budget", "常驻规则的 Token 预算", "常時適用ルールのトークン予算", "path rules token budget 令牌预算 トークン予算"),
            row("memory", "memory.title", "Project Memory", "项目记忆", "プロジェクトメモリ", "project memory conventions facts 项目记忆 プロジェクトメモリ"),
            row("memory", "memory.searchPlaceholder", "Recall project memory…", "检索项目记忆…", "プロジェクトメモリを検索…", "recall search project memories 检索记忆 メモリ検索"),

            // MCP & Hooks
            row("mcp", "settings.subTabMcp", "MCP", "MCP", "MCP", "mcp servers model context protocol 服务配置 MCP サーバー"),
            row("mcp", "devTools.scope", "Configuration scope", "配置范围", "設定の適用範囲", "mcp scope global user project .mcp.json 全局 项目 スコープ"),
            row("mcp", "devTools.addServer", "Add MCP server", "添加 MCP 服务器", "MCP サーバーを追加", "add mcp server stdio http transport 添加服务器 サーバー追加"),
            row("hooks", "hooks.title", "Lifecycle Hooks", "生命周期 Hooks", "ライフサイクルフック", "lifecycle hook pretooluse posttooluse 生命周期钩子 ライフサイクルフック"),
            row("hooks", "hooks.addHook", "Add Hook", "添加 Hook", "フックを追加", "create lifecycle hook 新增钩子 フック追加"),
            row("hooks", "devTools.recentRuns", "Recent hook runs", "近期 Hook 运行记录", "最近のフック実行", "hook execution history logs 执行记录 実行履歴"),

            // Skills & Plugins
            row("skills", "settings.agentBundledSkills", "Built-in orchestration skills", "内置编排技能", "組み込みのオーケストレーションスキル", "builtin orchestration skills orbit advisor committee 编排技能 内蔵スキル"),
            row("skills", "managedSkills.title", "SKILL.md workflows", "SKILL.md 工作流", "SKILL.md ワークフロー", "SKILL.md workflows agent skills 自定义技能 エージェントスキル"),
            row("skills", "managedSkills.create", "New skill", "新建技能", "スキルを作成", "create skill 创建技能 スキル作成"),
            row("skills", "managedSkills.import", "Import skill", "导入技能", "スキルをインポート", "import skill install path markdown 导入技能 スキルをインポート"),
            row("plugins", "plugins.title", "WASM Plugins", "WASM 插件", "WASM プラグイン", "wasm plugins extensions 插件 プラグイン"),
            row("plugins", "plugins.installSection", "Install plugin", "安装插件", "プラグインをインストール", "install wasm plugin 安装插件 プラグインをインストール"),

            // Channels
            row("channels", "im.configuredChannels", "Configured Channels", "已配置频道", "設定済みチャンネル", "channel connections lark feishu telegram slack discord wechat 飞书 渠道 チャネル"),
            row("channels", "im.addChannel", "Add Channel", "添加频道", "チャンネルを追加", "add channel bot webhook 添加机器人 チャネル追加"),
        ])

        return list
    }()

    /// Trilingual fuzzy row-level search across English, Simplified Chinese, Japanese labels and keywords.
    public static func search(_ query: String) -> [OrbitSettingsSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var matches: [(entry: OrbitSettingsSearchEntry, score: Int, idx: Int)] = []
        for (idx, entry) in entries.enumerated() {
            var bestScore: Int?
            for (field, boost) in [
                (entry.labelEn, 40),
                (entry.labelZh, 40),
                (entry.labelJa, 40),
                (entry.keywords, 0),
            ] {
                if let hit = OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: field) {
                    let s = hit.score + boost
                    if let cur = bestScore {
                        if s > cur { bestScore = s }
                    } else {
                        bestScore = s
                    }
                }
            }
            if let score = bestScore {
                matches.append((entry, score, idx))
            }
        }

        matches.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.idx < rhs.idx
        }
        return matches.map { OrbitSettingsSearchMatch(entry: $0.entry, score: $0.score) }
    }
}
