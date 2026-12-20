import Foundation
import SwiftUI

// MARK: - Drawer presentation

public struct OrbitSidebarConversationRow: Equatable, Sendable {
    public enum StatusDot: Equatable, Sendable { case warning, danger, running, unread }

    public let conversation: FfiSidebarConversation
    public let modelLabel: String
    public let effortLabel: String?
    public let statusBadge: OrbitFormatters.CompactAgentStatusBadge?
    public let rightLabel: String
    public let isUnread: Bool
    public let isPinned: Bool
    public let isSelected: Bool
    public let hasUnsentDraft: Bool
    public let hostDisplayName: String?
    public let effectiveProjectRoot: String
    public let semanticHandle: String?
    public let avatarStatusDot: StatusDot?
    public let projectName: String
    public let projectId: String?
    public let workspaceId: String?
}

public struct OrbitSidebarDisplayRow: Identifiable, Equatable, Sendable {
    public enum Section: String, Sendable { case attention, pinned, projects, searchConversations, searchProjects, search }
    public enum Kind: Equatable, Sendable {
        case attentionRow(OrbitSidebarConversationRow)
        case sectionHeader(count: Int?)
        case emptyProjectBanner(isFiltered: Bool)
        case projectHeader(projectId: String, index: Int, total: Int, isCollapsed: Bool)
        case organizingProgress(FfiWorkspaceOrganizeStatus)
        case workspaceHeader(projectId: String, workspaceId: String, isCollapsed: Bool)
        case emptyWorkspacePlaceholder(projectId: String, workspaceId: String)
        case inboxHeader(projectId: String, agentIds: [String], isCollapsed: Bool)
        case sessionRow(OrbitSidebarConversationRow)
        case showMoreLess(projectId: String, hiddenCount: Int, isExpanded: Bool)
        case searchGlobalButton
        case searchEmptyState(query: String)
        case searchProjectRow(hostId: String, name: String, cwd: String, branch: String?, hostDisplayName: String?)
    }

    public let id: String
    public let section: Section
    public let kind: Kind
}

public struct OrbitProjectWorkspaceSplit: Equatable, Sendable {
    public let active: [FfiWorkspaceSummary]
    public let archived: [FfiWorkspaceSummary]
}

public struct OrbitSidebarHeaderStatus: Equatable, Sendable {
    public var hasAwaitingPermission = false
    public var awaitingCount = 0
    public var errorCount = 0
    public var hasForegroundRunning = false
    public var runningCount = 0
    public var hasUnreadSettled = false
    public var unreadCount = 0
    public var timerCount = 0
    public var activeThreadCount = 0
    public var soleMemberTitle: String? = nil
    public var hasActiveMember = false
}

public struct OrbitSidebarProjectHeaderMeta: Equatable, Sendable {
    public let hasCollapsedApproval: Bool
    public let hasCollapsedError: Bool
    public let hasCollapsedRunning: Bool
    public let hasCollapsedUnread: Bool
    public let hostProjectSortOrderKeys: [String]
    public let hostProjectIndex: Int
    let normalizedDirectoryKeys: Set<String>
}

struct OrbitSidebarProjectionSnapshot: Equatable, Sendable {
    var rows: [OrbitSidebarDisplayRow] = []
    var projectsById: [String: FfiSidebarProjectGroup] = [:]
    var projectWorkspacesByProjectId: [String: OrbitProjectWorkspaceSplit] = [:]
    var curatedActiveWorkspacesByProjectId: [String: [FfiSidebarWorkspaceGroup]] = [:]
    var projectsWithCuratedWorkspaces: Set<String> = []
    var workspacesByKey: [String: FfiSidebarWorkspaceGroup] = [:]
    var workspaceStatusByKey: [String: OrbitSidebarHeaderStatus] = [:]
    var projectHeaderMetaById: [String: OrbitSidebarProjectHeaderMeta] = [:]
}

@MainActor
public final class OrbitSidebarState: ObservableObject {
    @Published private(set) var snapshot = OrbitSidebarProjectionSnapshot()
    public var rows: [OrbitSidebarDisplayRow] { snapshot.rows }
    public var projectsById: [String: FfiSidebarProjectGroup] { snapshot.projectsById }
    public var projectWorkspacesByProjectId: [String: OrbitProjectWorkspaceSplit] { snapshot.projectWorkspacesByProjectId }
    var curatedActiveWorkspacesByProjectId: [String: [FfiSidebarWorkspaceGroup]] {
        snapshot.curatedActiveWorkspacesByProjectId
    }
    public var projectsWithCuratedWorkspaces: Set<String> { snapshot.projectsWithCuratedWorkspaces }
    var workspacesByKey: [String: FfiSidebarWorkspaceGroup] { snapshot.workspacesByKey }
    public var workspaceStatusByKey: [String: OrbitSidebarHeaderStatus] { snapshot.workspaceStatusByKey }
    public var projectHeaderMetaById: [String: OrbitSidebarProjectHeaderMeta] { snapshot.projectHeaderMetaById }

    public internal(set) var expandedMoreProjectIds: Set<String> = []
    public internal(set) var collapsedProjectIds: Set<String> = []
    public internal(set) var expandedWorkspaceIds: Set<String> = []
    public internal(set) var collapsedWorkspaceIds: Set<String> = []
    public internal(set) var collapsedInboxProjectIds: Set<String> = []
    @Published public internal(set) var drawerSearchQuery = ""

    public init() {}

    func applySnapshot(_ snapshot: OrbitSidebarProjectionSnapshot) {
        if self.snapshot != snapshot {
            self.snapshot = snapshot
        }
    }
}

struct OrbitSidebarProjectionBuilder: Sendable {
    let expandedMoreProjectIds: Set<String>
    let collapsedProjectIds: Set<String>
    let expandedWorkspaceIds: Set<String>
    let collapsedWorkspaceIds: Set<String>
    let collapsedInboxProjectIds: Set<String>
    let draftAgentKeys: Set<String>
    let threadManualOrder: [String: [String]]
    let useManualOrder: Bool

    static func workspaceKey(projectId: String, workspaceId: String) -> String {
        "\(projectId)::\(workspaceId)"
    }

    static func pathKey(_ hostId: String, _ path: String) -> String {
        "\(hostId)::\(OrbitPathLogic.normalizePath(path))"
    }

    private static func isConversationVisible(_ conv: FfiSidebarConversation) -> Bool {
        !conv.agent.isPersonalRouter
            && !OrbitWorkspaceNavigationLogic.isSubagentCard(
                parentAgentId: conv.agent.parentAgentId,
                sessionTierLabel: conv.agent.labels["orbit.session_tier"]
            )
    }

    private static func applyManualOrder(
        _ conversations: [FfiSidebarConversation],
        orderedIds: [String]?
    ) -> [FfiSidebarConversation] {
        guard let orderedIds, !orderedIds.isEmpty, conversations.count > 1 else {
            return conversations
        }
        var rank: [String: Int] = [:]
        rank.reserveCapacity(orderedIds.count)
        for (idx, id) in orderedIds.enumerated() where rank[id] == nil {
            rank[id] = idx
        }
        return conversations.enumerated().sorted { lhs, rhs in
            let lr = rank[lhs.element.agent.agentId] ?? Int.max
            let rr = rank[rhs.element.agent.agentId] ?? Int.max
            if lr != rr { return lr < rr }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func headerStatus(
        _ conversations: [FfiSidebarConversation],
        selectedHostId: String?,
        selectedAgentId: String?
    ) -> OrbitSidebarHeaderStatus {
        let visible = conversations.filter(isConversationVisible)
        var status = OrbitSidebarHeaderStatus()
        status.activeThreadCount = visible.count
        if visible.count == 1, let sole = visible.first {
            status.soleMemberTitle = OrbitWorkspaceNavigationLogic.resolveEffectiveSessionTitle(
                title: sole.agent.title,
                handle: sole.agent.handle,
                fallback: ""
            )
        }
        for conversation in visible {
            let agent = conversation.agent
            let selected = conversation.hostId == selectedHostId && agent.agentId == selectedAgentId
            if selected { status.hasActiveMember = true }
            if agent.isAwaitingPermission {
                status.hasAwaitingPermission = true
                status.awaitingCount += 1
            }
            if agent.statusLabel == "Error" || agent.attentionLabel == "error" {
                status.errorCount += 1
            }
            let running = agent.isForegroundRunning || agent.isAsyncWorkRunning
            if running {
                status.hasForegroundRunning = true
                status.runningCount += 1
            }
            if agent.isTimerWaiting {
                status.timerCount += 1
            }
            let unreadSettled = !selected && !agent.isForegroundRunning && !agent.isAwaitingPermission
                && (agent.attentionLabel == "manual_unread"
                    || agent.attentionLabel == "error"
                    || (conversation.isUnread && !agent.isSessionInFlight))
            if unreadSettled {
                status.hasUnreadSettled = true
                status.unreadCount += 1
            }
        }
        return status
    }

    private struct ProjectMembership: Equatable {
        let projectId: String
        let hostId: String
        let roots: Set<String>
        let workspaceIds: Set<String>
    }

    func build(
        sidebar: FfiFleetSidebar?, hosts: [FfiHostCard], details: [String: FfiHostDetail],
        selectedHostId: String?, selectedAgentId: String?, query: String, isFiltered: Bool
    ) -> OrbitSidebarProjectionSnapshot {
        // C14: Keep home workspace if it has either conversations OR curated workspaces.
        let projects = (sidebar?.projects ?? []).filter {
            !($0.isHomeWorkspace && $0.conversations.isEmpty && $0.workspaces.isEmpty)
        }
        var snapshot = OrbitSidebarProjectionSnapshot()
        snapshot.projectsById = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        snapshot.projectWorkspacesByProjectId = workspaceIndex(projects: projects, details: details)
        let orderByHost = Dictionary(grouping: projects, by: \.hostId).mapValues { $0.map(\.sortOrderKey) }
        var nextIndexByHost: [String: Int] = [:]
        for project in projects {
            let curated = project.workspaces.filter { $0.isCurated || $0.isMultiAgent }
            if !curated.isEmpty {
                snapshot.projectsWithCuratedWorkspaces.insert(project.id)
                snapshot.curatedActiveWorkspacesByProjectId[project.id] = curated
            }
            for workspace in curated {
                let key = Self.workspaceKey(projectId: project.id, workspaceId: workspace.workspaceId)
                snapshot.workspacesByKey[key] = workspace
                snapshot.workspaceStatusByKey[key] = Self.headerStatus(
                    workspace.conversations,
                    selectedHostId: selectedHostId,
                    selectedAgentId: selectedAgentId
                )
            }
            // C11: Respect server auto-expand when activeUnread filter is enabled.
            let collapsed = isFiltered ? project.isCollapsed : collapsedProjectIds.contains(project.id)
            let status = collapsed
                ? Self.headerStatus(
                    project.conversations,
                    selectedHostId: selectedHostId,
                    selectedAgentId: selectedAgentId
                )
                : OrbitSidebarHeaderStatus()
            let index = nextIndexByHost[project.hostId, default: 0]
            nextIndexByHost[project.hostId] = index + 1
            snapshot.projectHeaderMetaById[project.id] = OrbitSidebarProjectHeaderMeta(
                hasCollapsedApproval: status.hasAwaitingPermission,
                hasCollapsedError: !status.hasAwaitingPermission && status.errorCount > 0,
                hasCollapsedRunning: !status.hasAwaitingPermission && status.errorCount == 0 && status.hasForegroundRunning,
                hasCollapsedUnread: !status.hasAwaitingPermission && status.errorCount == 0 && !status.hasForegroundRunning && status.hasUnreadSettled,
                hostProjectSortOrderKeys: orderByHost[project.hostId] ?? [],
                hostProjectIndex: index,
                normalizedDirectoryKeys: Set(project.directories.filter { !$0.isEmpty }.map { Self.pathKey(project.hostId, $0) })
            )
        }
        let rawNames = Dictionary(hosts.map { ($0.hostId, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        let names = Dictionary(
            hosts.map { ($0.hostId, OrbitFormatters.compactHostLabel(for: $0, in: hosts)) },
            uniquingKeysWith: { first, _ in first }
        )
        let pinnedKeys = Set((sidebar?.pinnedConversations ?? []).map { sessionKey($0) })
        let projectsByRoot = Dictionary(projects.flatMap { project in
            ([project.primaryCwd] + project.directories).map { (Self.pathKey(project.hostId, $0), project) }
        }, uniquingKeysWith: { first, _ in first })
        var modelLabels: [OrbitDecisionSessionKey: String] = [:]
        var next: [OrbitSidebarDisplayRow] = []
        var seenRowIds = Set<String>()

        func append(_ section: OrbitSidebarDisplayRow.Section, _ id: String, _ kind: OrbitSidebarDisplayRow.Kind) {
            let fullId = "\(section.rawValue)::\(id)"
            // SwiftUI `List(.plain)` uses `UICollectionViewDiffableDataSource`, which throws
            // `NSInternalInconsistencyException` on duplicate item identifiers.
            guard seenRowIds.insert(fullId).inserted else { return }
            next.append(.init(id: fullId, section: section, kind: kind))
        }
        func isSelected(_ conv: FfiSidebarConversation) -> Bool {
            conv.hostId == selectedHostId && conv.agent.agentId == selectedAgentId
        }
        func isVisible(_ conv: FfiSidebarConversation) -> Bool {
            Self.isConversationVisible(conv)
        }
        func conversationRow(
            _ conv: FfiSidebarConversation, project: FfiSidebarProjectGroup?,
            workspaceId: String? = nil, inInbox: Bool = false, search: Bool = false
        ) -> OrbitSidebarConversationRow {
            let agent = conv.agent
            let selected = isSelected(conv)
            let running = agent.isForegroundRunning || agent.isAsyncWorkRunning
            let unread = !selected && !agent.isForegroundRunning && !agent.isAwaitingPermission
                && (agent.attentionLabel == "manual_unread" || agent.attentionLabel == "error"
                    || (conv.isUnread && !agent.isSessionInFlight))
            let badge = OrbitFormatters.compactAgentStatusSummary(for: agent)
            let key = sessionKey(conv)
            let model = modelLabels[key] ?? OrbitFormatters.compactAgentModelLabel(
                agent: agent, catalogs: details[conv.hostId]?.providerCatalogs ?? []
            )
            modelLabels[key] = model
            let handle = agent.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let semanticHandle = (workspaceId != nil || inInbox) && !handle.isEmpty
                && !OrbitFormatters.isGenericHarnessHandle(handle) ? (handle.hasPrefix("@") ? handle : "@\(handle)") : nil
            let dot: OrbitSidebarConversationRow.StatusDot?
            if agent.isAwaitingPermission { dot = .warning }
            else if badge?.isDanger == true { dot = .danger }
            else if running { dot = .running }
            else { dot = unread ? .unread : nil }
            let projectName = project?.name ?? OrbitFormatters.shortPath(agent.cwd)
            let hasUnsentDraft = !selected && draftAgentKeys.contains("\(conv.hostId)::\(agent.agentId)")
            return OrbitSidebarConversationRow(
                conversation: conv, modelLabel: model, effortLabel: agent.effort.map(OrbitFormatters.compactEffortLabel),
                statusBadge: badge, rightLabel: search && project != nil ? projectName :
                    (running ? "now" : OrbitFormatters.relativeUpdatedTime(rfc3339: agent.updatedAtRfc3339)),
                isUnread: unread, isPinned: conv.isPinned || pinnedKeys.contains(key), isSelected: selected,
                hasUnsentDraft: hasUnsentDraft,
                hostDisplayName: names[conv.hostId], effectiveProjectRoot: project?.primaryCwd ?? agent.cwd,
                semanticHandle: semanticHandle, avatarStatusDot: dot, projectName: projectName,
                projectId: project?.id, workspaceId: workspaceId
            )
        }
        func appendSession(
            _ section: OrbitSidebarDisplayRow.Section, _ conv: FfiSidebarConversation,
            project: FfiSidebarProjectGroup?, workspaceId: String? = nil, inInbox: Bool = false
        ) {
            let id = OrbitSidebarLogic.scopedRowId(
                section: section.rawValue, hostId: conv.hostId, agentId: conv.agent.agentId,
                containerId: workspaceId ?? project?.id
            )
            let row = conversationRow(conv, project: project, workspaceId: workspaceId, inInbox: inInbox,
                                      search: section == .searchConversations)
            append(section, id, section == .attention ? .attentionRow(row) : .sessionRow(row))
        }

        let attention = (sidebar?.needsAttention ?? []).filter { isVisible($0) || $0.agent.isAwaitingPermission }
        var pinnedSeen = Set(attention.map(sessionKey))
        let pinned = (sidebar?.pinnedConversations ?? []).filter { isVisible($0) && pinnedSeen.insert(sessionKey($0)).inserted }
        // C2: Deduplicate promoted Needs Attention & Pinned threads from project/workspace trees.
        let promotedKeys = Set(attention.map(sessionKey)).union(pinned.map(sessionKey))
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanQuery.isEmpty {
            append(.search, "global", .searchGlobalButton)
            var seen = Set<OrbitDecisionSessionKey>()
            // C1: Trust Rust `fleetSidebarRequest` query matching directly (preserves `@host:`,
            // `@provider:`, multi-term, and title/handle/summary matching without client re-filtering).
            func addRustMatch(_ conv: FfiSidebarConversation, project: FfiSidebarProjectGroup?) {
                guard isVisible(conv), seen.insert(sessionKey(conv)).inserted else { return }
                if seen.count == 1 { append(.searchConversations, "header", .sectionHeader(count: nil)) }
                appendSession(.searchConversations, conv, project: project)
            }
            for conv in attention { addRustMatch(conv, project: projectsByRoot[Self.pathKey(conv.hostId, conv.agent.cwd)]) }
            for conv in pinned { addRustMatch(conv, project: projectsByRoot[Self.pathKey(conv.hostId, conv.agent.cwd)]) }
            for project in projects {
                for workspace in project.workspaces {
                    for conv in workspace.conversations { addRustMatch(conv, project: project) }
                }
                for conv in project.conversations + project.unclassifiedConversations {
                    addRustMatch(conv, project: project)
                }
            }
            var seenPaths = Set<String>()
            func addProject(id: String, host: String, name: String, cwd: String, branch: String?, trustRustMatch: Bool) {
                guard !cwd.isEmpty else { return }
                if !trustRustMatch {
                    guard OrbitSidebarLogic.matchesSearch(
                        query: cleanQuery, fields: [name, cwd, branch, names[host], rawNames[host]]
                    ) else { return }
                }
                guard seenPaths.insert(Self.pathKey(host, cwd)).inserted else { return }
                if seenPaths.count == 1 { append(.searchProjects, "header", .sectionHeader(count: nil)) }
                append(.searchProjects, id, .searchProjectRow(hostId: host, name: name, cwd: cwd, branch: branch, hostDisplayName: names[host]))
            }
            for project in projects {
                addProject(
                    id: project.id, host: project.hostId, name: project.name,
                    cwd: project.primaryCwd, branch: project.gitBranch, trustRustMatch: true
                )
            }
            for host in hosts {
                for repo in details[host.hostId]?.discoveredProjects ?? [] {
                    addProject(id: "repo::\(host.hostId)::\(repo.path)", host: host.hostId,
                               name: repo.name.isEmpty ? OrbitFormatters.shortPath(repo.path) : repo.name,
                               cwd: repo.path, branch: repo.gitBranch, trustRustMatch: false)
                }
            }
            if seen.isEmpty && seenPaths.isEmpty { append(.search, "empty", .searchEmptyState(query: cleanQuery)) }
        } else {
            if !attention.isEmpty {
                append(.attention, "header", .sectionHeader(count: attention.count))
                for conv in attention { appendSession(.attention, conv, project: projectsByRoot[Self.pathKey(conv.hostId, conv.agent.cwd)]) }
            }
            if !pinned.isEmpty {
                append(.pinned, "header", .sectionHeader(count: nil))
                for conv in pinned { appendSession(.pinned, conv, project: projectsByRoot[Self.pathKey(conv.hostId, conv.agent.cwd)]) }
            }
            if projects.isEmpty { append(.projects, "empty", .emptyProjectBanner(isFiltered: isFiltered)) }

            for (index, project) in projects.enumerated() {
                let collapsed = isFiltered ? project.isCollapsed : collapsedProjectIds.contains(project.id)
                append(.projects, "project::\(project.id)", .projectHeader(
                    projectId: project.id, index: index, total: projects.count, isCollapsed: collapsed
                ))
                guard !collapsed else { continue }
                let organize = details[project.hostId]?.workspaceOrganizeStatus
                let progress = organize?[project.primaryCwd] ?? organize?.first {
                    OrbitPathLogic.areCanonicalPathsEqual($0.key, project.primaryCwd)
                }?.value
                if let progress, progress.phase == .running {
                    append(.projects, "organize::\(project.id)", .organizingProgress(progress))
                }
                let curated = snapshot.curatedActiveWorkspacesByProjectId[project.id] ?? []
                for workspace in curated {
                    let workspaceKey = Self.workspaceKey(projectId: project.id, workspaceId: workspace.workspaceId)
                    // C6: Curated workspaces default to collapsed single rows (Desktop `#182` parity).
                    let isExpanded = OrbitWorkspaceNavigationLogic.isWorkspaceInlineExpanded(
                        workspaceId: workspace.workspaceId,
                        expandedWorkspaceIds: expandedWorkspaceIds,
                        isSearching: false,
                        isActiveUnreadFilter: isFiltered,
                        serverIsCollapsed: workspace.isCollapsed
                    )
                    append(.projects, "workspace::\(workspaceKey)", .workspaceHeader(
                        projectId: project.id, workspaceId: workspace.workspaceId, isCollapsed: !isExpanded
                    ))
                    guard isExpanded else { continue }
                    let wsManualScope = "ws:\(project.hostId)::\(workspace.workspaceId)"
                    let baseWorkspaceConversations = workspace.conversations
                        .filter { isVisible($0) && !promotedKeys.contains(sessionKey($0)) }
                    let conversations = useManualOrder
                        ? Self.applyManualOrder(baseWorkspaceConversations, orderedIds: threadManualOrder[wsManualScope])
                        : baseWorkspaceConversations
                    if conversations.isEmpty && workspace.conversations.filter(isVisible).isEmpty {
                        append(.projects, "workspace-empty::\(workspaceKey)",
                               .emptyWorkspacePlaceholder(projectId: project.id, workspaceId: workspace.workspaceId))
                    }
                    for conv in conversations {
                        appendSession(.projects, conv, project: project, workspaceId: workspace.workspaceId)
                    }
                }
                // C16: Render unclassified conversations flat beneath curated workspaces
                // (no legacy collapsible "Unassigned (N)" inbox wrapper).
                let projManualScope = "proj:\(project.hostId)::\(OrbitPathLogic.normalizePath(project.primaryCwd))"
                let rawUnfiled = (curated.isEmpty ? project.conversations : project.unclassifiedConversations)
                    .filter { isVisible($0) && !promotedKeys.contains(sessionKey($0)) }
                let conversations = useManualOrder
                    ? Self.applyManualOrder(rawUnfiled, orderedIds: threadManualOrder[projManualScope])
                    : rawUnfiled
                guard !conversations.isEmpty else { continue }
                let limit = 5
                let expanded = expandedMoreProjectIds.contains(project.id)
                    || (conversations.firstIndex(where: isSelected) ?? -1) >= limit
                for conv in conversations.prefix(expanded ? conversations.count : limit) {
                    appendSession(.projects, conv, project: project, inInbox: false)
                }
                if conversations.count > limit {
                    append(.projects, "more::\(project.id)", .showMoreLess(
                        projectId: project.id, hiddenCount: conversations.count - limit, isExpanded: expanded
                    ))
                }
            }
        }
        snapshot.rows = next
        return snapshot
    }

    private func sessionKey(_ conv: FfiSidebarConversation) -> OrbitDecisionSessionKey {
        OrbitDecisionSessionKey(hostId: conv.hostId, agentId: conv.agent.agentId)
    }

    private func workspaceIndex(
        projects: [FfiSidebarProjectGroup], details: [String: FfiHostDetail]
    ) -> [String: OrbitProjectWorkspaceSplit] {
        let membership = projects.map { project in
            ProjectMembership(
                projectId: project.id, hostId: project.hostId,
                roots: Set(project.directories + [project.primaryCwd]),
                workspaceIds: Set(project.workspaceIds + project.workspaces.map(\.workspaceId))
            )
        }
        var projectIdsByWorkspace: [String: Set<String>] = [:]
        var projectIdsByRoot: [String: Set<String>] = [:]
        var next: [String: (active: [FfiWorkspaceSummary], archived: [FfiWorkspaceSummary])] = [:]
        for project in membership {
            next[project.projectId] = ([], [])
            for workspaceId in project.workspaceIds {
                projectIdsByWorkspace["\(project.hostId)::\(workspaceId)", default: []].insert(project.projectId)
            }
            for path in project.roots where !path.isEmpty {
                projectIdsByRoot[Self.pathKey(project.hostId, path), default: []].insert(project.projectId)
            }
        }
        func index(_ items: [String: [FfiWorkspaceSummary]], archived: Bool) {
            for (hostId, workspaces) in items {
                for workspace in workspaces {
                    var ids = projectIdsByWorkspace["\(hostId)::\(workspace.workspaceId)"] ?? []
                    for path in [workspace.projectRoot, workspace.sourceCwd, workspace.cwd].compactMap({ $0 }) where !path.isEmpty {
                        ids.formUnion(projectIdsByRoot[Self.pathKey(hostId, path)] ?? [])
                    }
                    for id in ids {
                        if archived { next[id]?.archived.append(workspace) }
                        else { next[id]?.active.append(workspace) }
                    }
                }
            }
        }
        index(details.mapValues(\.workspaces), archived: false)
        index(details.mapValues(\.archivedWorkspaces), archived: true)
        return next.mapValues { OrbitProjectWorkspaceSplit(active: $0.active, archived: $0.archived) }
    }
}
