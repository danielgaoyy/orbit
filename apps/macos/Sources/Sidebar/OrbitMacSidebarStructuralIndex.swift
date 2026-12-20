import CoreGraphics
import Foundation

// MARK: - 120Hz Flat Virtualized Sidebar Row Models & Structural Cache

public struct OrbitSidebarConversationRowModel: Equatable, Sendable {
    public enum SectionKind: Equatable, Sendable {
        case attention
        case pinned
        case workspace
        case unclassified
    }

    public let threadKey: String
    public let hostId: String
    public let agentId: String
    public let title: String
    public let contextLabel: String?
    public let isPinned: Bool
    public let isSelected: Bool
    public let isUnread: Bool
    public let isRunning: Bool
    public let isAlertOrActive: Bool
    public let canQuickArchive: Bool
    public let leftGlyph: OrbitMacSidebarLeftGlyph
    public let worktreeBranch: String?
    public let updatedEpochSec: TimeInterval?
    public let leadingIndent: CGFloat
    public let projectId: String?
    public let workspaceId: String?
    public let scopeKey: String
    public let sectionKind: SectionKind
    public let cwd: String
    public let isWorktree: Bool
    public let isProjectGitRepo: Bool
    public let isSubagent: Bool
    public let isRoutedConversation: Bool
    public let isForegroundRunning: Bool
    public let hasUnsentDraft: Bool
    public let isKeyboardFocused: Bool
    public let isGroupedChild: Bool
    public let matchedTitleIndices: [Int]?
    public let tooltip: String

    public init(
        threadKey: String,
        hostId: String,
        agentId: String,
        title: String,
        contextLabel: String?,
        isPinned: Bool,
        isSelected: Bool,
        isUnread: Bool,
        isRunning: Bool,
        isAlertOrActive: Bool,
        canQuickArchive: Bool,
        leftGlyph: OrbitMacSidebarLeftGlyph,
        worktreeBranch: String?,
        updatedEpochSec: TimeInterval?,
        leadingIndent: CGFloat,
        projectId: String?,
        workspaceId: String?,
        scopeKey: String,
        sectionKind: SectionKind,
        cwd: String,
        isWorktree: Bool,
        isProjectGitRepo: Bool,
        isSubagent: Bool,
        isRoutedConversation: Bool,
        isForegroundRunning: Bool,
        hasUnsentDraft: Bool,
        isKeyboardFocused: Bool,
        isGroupedChild: Bool,
        matchedTitleIndices: [Int]?,
        tooltip: String = ""
    ) {
        self.threadKey = threadKey
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.contextLabel = contextLabel
        self.isPinned = isPinned
        self.isSelected = isSelected
        self.isUnread = isUnread
        self.isRunning = isRunning
        self.isAlertOrActive = isAlertOrActive
        self.canQuickArchive = canQuickArchive
        self.leftGlyph = leftGlyph
        self.worktreeBranch = worktreeBranch
        // Running rows render the trailing spinner rather than a timestamp; suppressing `updatedEpochSec`
        // keeps `.equatable()` stable across 30Hz `updatedAtRfc3339` streaming ticks.
        self.updatedEpochSec = isRunning ? nil : updatedEpochSec
        self.leadingIndent = leadingIndent
        self.projectId = projectId
        self.workspaceId = workspaceId
        self.scopeKey = scopeKey
        self.sectionKind = sectionKind
        self.cwd = cwd
        self.isWorktree = isWorktree
        self.isProjectGitRepo = isProjectGitRepo
        self.isSubagent = isSubagent
        self.isRoutedConversation = isRoutedConversation
        self.isForegroundRunning = isForegroundRunning
        self.hasUnsentDraft = hasUnsentDraft
        self.isKeyboardFocused = isKeyboardFocused
        self.isGroupedChild = isGroupedChild
        self.matchedTitleIndices = matchedTitleIndices
        self.tooltip = tooltip
    }
}

public struct OrbitSidebarProjectHeaderModel: Equatable, Sendable {
    public let projectId: String
    public let hostId: String
    public let name: String
    public let primaryCwd: String
    public let pinnedProjectId: String?
    public let hostDisplayName: String?
    public let hostConnectionState: FfiConnectionState?
    public let showHostName: Bool
    public let isHostDisconnected: Bool
    public let isCollapsed: Bool
    public let collapsedHasSelectedChild: Bool
    public let collapsedBadge: OrbitMacCollapsedProjectBadge
    public let isLocalHost: Bool
    public let sshAlias: String?
    public let isGitRepo: Bool
    public let isOrganizing: Bool
    public let organizeStatusMessage: String?
    public let unclassifiedAgentIds: [String]
    public let activeConversationCount: Int
    public let runningConversationCount: Int
    public let sortOrderKey: String
    public let canReorder: Bool
}

public struct OrbitSidebarWorkspaceHeaderModel: Equatable, Sendable {
    public let projectId: String
    public let workspaceId: String
    public let title: String
    public let peerCount: UInt32
    public let leadingIndent: CGFloat
    public let isCollapsed: Bool
    public let collapsedHasSelectedMember: Bool
    public let hostId: String
    public let cwd: String
    public let gitBranch: String?
    public let isWorktree: Bool
    public let isCurated: Bool
    public let isLocalHost: Bool
    public let sshAlias: String?
    public let hasConflict: Bool
    public let signal: OrbitMacCuratedWorkspaceSignal
    public let soleMemberSubtitle: String?
    public let activeMemberCount: Int
    public let runningMemberCount: Int
    public let primaryAgentId: String?
    public let isProjectGitRepo: Bool
    public let scopeKey: String
}

public enum OrbitSidebarFlatRow: Identifiable, Equatable, Sendable {
    case attentionHeader(count: Int)
    case pinnedHeader(count: Int)
    case projectsHeader(projectCount: Int, hasFilterActive: Bool, anyProjectExpanded: Bool)
    case filterBanner
    case projectHeader(OrbitSidebarProjectHeaderModel)
    case inlineCreateGroup(projectId: String, hostId: String, projectRoot: String, moveAgentId: String?)
    case workspaceHeader(OrbitSidebarWorkspaceHeaderModel)
    case workspaceEmptyHint(projectId: String, workspaceId: String, allMembersPromoted: Bool)
    case conversation(OrbitSidebarConversationRowModel)
    case projectEmptyFiltered(projectId: String)
    case projectEmptyAction(projectId: String, hostId: String, primaryCwd: String)
    case projectShowMore(projectId: String, hiddenCount: Int)
    case projectShowLess(projectId: String)
    case emptyProjects(hasFilterActive: Bool)
    case emptyFilterResults(query: String)

    public var id: String {
        switch self {
        case .attentionHeader: return "__orbit_hdr_attention__"
        case .pinnedHeader: return "__orbit_hdr_pinned__"
        case .projectsHeader: return "__orbit_hdr_projects__"
        case .filterBanner: return "__orbit_filter_banner__"
        case let .projectHeader(m): return "__orbit_proj__::\(m.projectId)"
        case let .inlineCreateGroup(projectId, _, _, _): return "__orbit_new_grp__::\(projectId)"
        case let .workspaceHeader(m): return "__orbit_ws__::\(m.projectId)::\(m.workspaceId)"
        case let .workspaceEmptyHint(projectId, workspaceId, _): return "__orbit_ws_empty__::\(projectId)::\(workspaceId)"
        case let .conversation(m): return m.threadKey
        case let .projectEmptyFiltered(projectId): return "__orbit_empty_filt__::\(projectId)"
        case let .projectEmptyAction(projectId, _, _): return "__orbit_empty_act__::\(projectId)"
        case let .projectShowMore(projectId, _): return "__orbit_more__::\(projectId)"
        case let .projectShowLess(projectId): return "__orbit_less__::\(projectId)"
        case .emptyProjects: return "__orbit_empty_projects__"
        case .emptyFilterResults: return "__orbit_empty_filter_results__"
        }
    }
}

/// Precomputed structural sidebar index rebuilt ONLY when `sidebar.revision` or `hosts` changes
/// (NOT when selection, collapse state, or hover changes).
public final class OrbitMacSidebarStructuralIndex {
    public struct ParsedConversation {
        public let item: FfiSidebarConversation
        public let threadKey: String
        public let title: String
        public let updatedEpochSec: TimeInterval?
    }

    public struct ParsedWorkspace {
        public let workspace: FfiSidebarWorkspaceGroup
        public let visibleMembers: [ParsedConversation]
        public let allMembers: [ParsedConversation]
    }

    public struct ParsedProject {
        public let project: FfiSidebarProjectGroup
        public let allVisible: [FfiSidebarConversation]
        public let unclassified: [ParsedConversation]
        public let curatedWorkspaces: [ParsedWorkspace]
    }

    public let sidebarRevision: UInt64
    public let rawSidebar: FfiFleetSidebar?
    public let hostsSignature: Int
    public let hostsById: [String: FfiHostCard]
    public let multiHost: Bool
    public let attentionItems: [ParsedConversation]
    public let pinnedItems: [ParsedConversation]
    public let promotedKeys: Set<String>
    public let projectNameByThreadKey: [String: String]
    public let projectIdByThreadKey: [String: String]
    public let workspaceTitleByThreadKey: [String: String]
    public let projectById: [String: FfiSidebarProjectGroup]
    public let workspaceByKey: [String: FfiSidebarWorkspaceGroup]
    public let conversationByKey: [String: FfiSidebarConversation]
    public let projects: [ParsedProject]

    public init(sidebar: FfiFleetSidebar?, hosts: [FfiHostCard], hostsSignature: Int = 0) {
        self.sidebarRevision = sidebar?.revision ?? 0
        self.rawSidebar = sidebar
        self.hostsSignature = hostsSignature
        var hostMap: [String: FfiHostCard] = Dictionary(minimumCapacity: hosts.count)
        for h in hosts {
            hostMap[h.hostId] = h
        }
        self.hostsById = hostMap
        self.multiHost = hosts.count > 1

        let rawProjects = sidebar?.projects ?? []
        var nameByThread: [String: String] = [:]
        var projIdByThread: [String: String] = [:]
        var wsTitleByThread: [String: String] = [:]
        var projById: [String: FfiSidebarProjectGroup] = Dictionary(minimumCapacity: rawProjects.count)
        var wsByKey: [String: FfiSidebarWorkspaceGroup] = [:]
        var convByKey: [String: FfiSidebarConversation] = [:]

        for project in rawProjects {
            projById[project.id] = project
            for ws in project.workspaces {
                wsByKey[OrbitMacSidebarPresentation.workspaceKey(hostId: project.hostId, workspaceId: ws.workspaceId)] = ws
                for conv in ws.conversations {
                    let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                    convByKey[key] = conv
                    if nameByThread[key] == nil { nameByThread[key] = project.name }
                    if projIdByThread[key] == nil { projIdByThread[key] = project.id }
                    if ws.isCurated && wsTitleByThread[key] == nil && !ws.title.isEmpty {
                        wsTitleByThread[key] = ws.title
                    }
                }
            }
            for conv in project.conversations {
                let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                if convByKey[key] == nil { convByKey[key] = conv }
                if nameByThread[key] == nil { nameByThread[key] = project.name }
                if projIdByThread[key] == nil { projIdByThread[key] = project.id }
            }
            for conv in project.unclassifiedConversations {
                let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                if convByKey[key] == nil { convByKey[key] = conv }
                if nameByThread[key] == nil { nameByThread[key] = project.name }
                if projIdByThread[key] == nil { projIdByThread[key] = project.id }
            }
        }
        for conv in (sidebar?.needsAttention ?? []) + (sidebar?.pinnedConversations ?? []) {
            let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
            if convByKey[key] == nil { convByKey[key] = conv }
        }

        self.projectNameByThreadKey = nameByThread
        self.projectIdByThreadKey = projIdByThread
        self.workspaceTitleByThreadKey = wsTitleByThread
        self.projectById = projById
        self.workspaceByKey = wsByKey
        self.conversationByKey = convByKey

        func parse(_ conv: FfiSidebarConversation) -> ParsedConversation {
            ParsedConversation(
                item: conv,
                threadKey: OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId),
                title: OrbitMacSidebarPresentation.effectiveTitle(for: conv.agent),
                updatedEpochSec: OrbitMacSidebarPresentation.parseRfc3339EpochSec(conv.agent.updatedAtRfc3339)
            )
        }

        // Enforce a single global `seenThreadKeys` across Attention -> Pinned -> Curated Workspaces
        // -> Unclassified so a flat `LazyVStack` can never emit duplicate conversation IDs.
        var seenThreadKeys: Set<String> = []

        var attention: [ParsedConversation] = []
        for conv in sidebar?.needsAttention ?? [] {
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(conv.agent) else { continue }
            let parsed = parse(conv)
            guard seenThreadKeys.insert(parsed.threadKey).inserted else { continue }
            attention.append(parsed)
        }
        self.attentionItems = attention

        var pinned: [ParsedConversation] = []
        for conv in sidebar?.pinnedConversations ?? [] {
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(conv.agent) else { continue }
            let parsed = parse(conv)
            guard seenThreadKeys.insert(parsed.threadKey).inserted else { continue }
            pinned.append(parsed)
        }
        self.pinnedItems = pinned

        let promoted = seenThreadKeys
        self.promotedKeys = promoted

        var seenProjectIds: Set<String> = []
        var parsedProjects: [ParsedProject] = []
        parsedProjects.reserveCapacity(rawProjects.count)
        for project in rawProjects {
            guard seenProjectIds.insert(project.id).inserted else { continue }
            let allVisible = OrbitMacSidebarPresentation.allVisibleConversations(for: project)

            var seenWorkspaceIds: Set<String> = []
            let curated: [ParsedWorkspace] = project.workspaces.compactMap { ws in
                guard ws.isCurated, seenWorkspaceIds.insert(ws.workspaceId).inserted else { return nil }
                var seenInWs: Set<String> = []
                var allWsMembers: [ParsedConversation] = []
                var unpromotedMembers: [ParsedConversation] = []
                for conv in ws.conversations where OrbitMacSidebarPresentation.isVisibleSidebarCard(conv.agent) {
                    let parsed = parse(conv)
                    if seenInWs.insert(parsed.threadKey).inserted {
                        allWsMembers.append(parsed)
                    }
                    if seenThreadKeys.insert(parsed.threadKey).inserted {
                        unpromotedMembers.append(parsed)
                    }
                }
                return ParsedWorkspace(
                    workspace: ws,
                    visibleMembers: unpromotedMembers,
                    allMembers: allWsMembers
                )
            }

            let unclassifiedRaw = OrbitMacSidebarPresentation.visibleUnclassifiedConversations(
                for: project,
                promotedKeys: promoted
            )
            var unclassified: [ParsedConversation] = []
            unclassified.reserveCapacity(unclassifiedRaw.count)
            for conv in unclassifiedRaw {
                let parsed = parse(conv)
                guard seenThreadKeys.insert(parsed.threadKey).inserted else { continue }
                unclassified.append(parsed)
            }

            parsedProjects.append(
                ParsedProject(
                    project: project,
                    allVisible: allVisible,
                    unclassified: unclassified,
                    curatedWorkspaces: curated
                )
            )
        }
        self.projects = parsedProjects
    }

    public static func hostsFingerprint(_ hosts: [FfiHostCard]) -> Int {
        var hasher = Hasher()
        hasher.combine(hosts.count)
        for h in hosts {
            hasher.combine(h.hostId)
            hasher.combine(h.displayName)
            hasher.combine(h.connectionState)
            hasher.combine(h.isLocal)
        }
        return hasher.finalize()
    }

    /// Flattens the cached structural index into deterministic `OrbitSidebarFlatRow` items suitable
    /// for a single virtualized `LazyVStack`, doing zero date parsing or subagent filtering.
    public func buildFlatRows(
        selectedHostId: String?,
        selectedAgentId: String?,
        activeCwd: String? = nil,
        isConversationMode: Bool,
        isDraftNewSession: Bool,
        hasFilterActive: Bool,
        bootIsReady: Bool,
        isProjectCollapsed: (FfiSidebarProjectGroup) -> Bool,
        collapsedWorkspaceIds: Set<String>,
        expandedMoreProjectIds: Set<String>,
        isWorkspaceExpanded: ((FfiSidebarWorkspaceGroup) -> Bool)? = nil,
        filterQuery: String = "",
        nonEmptyDraftKeys: Set<String> = [],
        keyboardFocusedKey: String? = nil,
        hiddenProjectKeys: Set<String> = [],
        threadManualOrder: [String: [String]] = [:],
        sortMode: FfiSidebarProjectSort = .recent,
        organizeStatusByProjectKey: [String: FfiWorkspaceOrganizeStatus] = [:],
        hostDetailsById: [String: FfiHostDetail] = [:],
        inlineCreateGroupTarget: OrbitMacInlineCreateGroupTarget? = nil
    ) -> [OrbitSidebarFlatRow] {
        let trimmedFilter = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isTextFiltering = !trimmedFilter.isEmpty

        let visibleProjects: [ParsedProject] = projects.filter { parsed in
            !OrbitMacSidebarPresentation.isProjectHiddenByOverlay(
                project: parsed.project,
                allVisibleConversations: parsed.allVisible,
                hiddenProjectKeys: hiddenProjectKeys,
                selectedHostId: selectedHostId,
                activeCwd: activeCwd
            )
        }

        var rows: [OrbitSidebarFlatRow] = []
        let estimatedCap = attentionItems.count + pinnedItems.count + visibleProjects.count * 6 + 4
        rows.reserveCapacity(estimatedCap)
        var seenRowIds: Set<String> = []
        seenRowIds.reserveCapacity(estimatedCap)

        func appendUnique(_ row: OrbitSidebarFlatRow) {
            if seenRowIds.insert(row.id).inserted {
                rows.append(row)
            }
        }

        func resolveHostName(for hostId: String) -> String {
            hostsById[hostId]?.displayName ?? ""
        }

        func makeConvModel(
            _ parsed: ParsedConversation,
            contextLabel: String?,
            isPinned: Bool,
            leadingIndent: CGFloat,
            projectId: String?,
            workspaceId: String?,
            scopeKey: String,
            sectionKind: OrbitSidebarConversationRowModel.SectionKind,
            isGroupedChild: Bool,
            matchedTitleIndices: [Int]?
        ) -> OrbitSidebarConversationRowModel {
            let item = parsed.item
            let isSelected = isConversationMode
                && !isDraftNewSession
                && selectedHostId == item.hostId
                && selectedAgentId == item.agent.agentId
            let isUnread = OrbitMacSidebarPresentation.isEffectiveUnread(
                conversation: item,
                selectedHostId: selectedHostId,
                selectedAgentId: selectedAgentId,
                isConversationMode: isConversationMode,
                isDraftNewSession: isDraftNewSession
            )
            let leftGlyph = OrbitMacSidebarPresentation.resolveLeftGlyph(
                agent: item.agent,
                isWorktree: item.isWorktree,
                isUnread: isUnread
            )
            let isRunning = item.agent.isRunningOrAsync
            let isAlertOrActive = isRunning
                || item.agent.isAwaitingPermission
                || item.agent.isErrorState
            let hasUnsentDraft = OrbitMacSidebarPresentation.hasUnsentDraft(
                hostId: item.hostId,
                agentId: item.agent.agentId,
                isSelected: isSelected,
                nonEmptyDraftKeys: nonEmptyDraftKeys
            )
            let resolvedProjectId = projectId ?? projectIdByThreadKey[parsed.threadKey]
            let project = resolvedProjectId.flatMap { projectById[$0] }
            let isProjectGitRepo = (project?.isGitRepo ?? false)
                || item.isWorktree
                || (item.agent.worktreeBranch?.isEmpty == false)

            return OrbitSidebarConversationRowModel(
                threadKey: parsed.threadKey,
                hostId: item.hostId,
                agentId: item.agent.agentId,
                title: parsed.title,
                contextLabel: contextLabel,
                isPinned: isPinned,
                isSelected: isSelected,
                isUnread: isUnread,
                isRunning: isRunning,
                isAlertOrActive: isAlertOrActive,
                canQuickArchive: item.agent.canQuickArchive,
                leftGlyph: leftGlyph,
                worktreeBranch: item.agent.worktreeBranch,
                updatedEpochSec: isRunning ? nil : parsed.updatedEpochSec,
                leadingIndent: leadingIndent,
                projectId: resolvedProjectId,
                workspaceId: workspaceId ?? (item.agent.workspaceId.isEmpty ? nil : item.agent.workspaceId),
                scopeKey: scopeKey,
                sectionKind: sectionKind,
                cwd: item.agent.cwd,
                isWorktree: item.isWorktree || (item.agent.worktreeBranch?.isEmpty == false),
                isProjectGitRepo: isProjectGitRepo,
                isSubagent: item.agent.parentAgentId != nil && !item.agent.isRoutedConversation,
                isRoutedConversation: item.agent.isRoutedConversation,
                isForegroundRunning: item.agent.isForegroundRunning,
                hasUnsentDraft: hasUnsentDraft,
                isKeyboardFocused: keyboardFocusedKey == parsed.threadKey,
                isGroupedChild: isGroupedChild,
                matchedTitleIndices: matchedTitleIndices,
                tooltip: ""
            )
        }

        // 1. Needs Attention
        let filteredAttention: [(ParsedConversation, [Int]?)] = attentionItems.compactMap { parsed in
            guard isTextFiltering else { return (parsed, nil) }
            let projName = projectNameByThreadKey[parsed.threadKey] ?? OrbitPathLogic.basename(parsed.item.agent.cwd)
            let res = OrbitMacSidebarPresentation.matchConversation(
                parsed.item,
                title: parsed.title,
                projectName: projName,
                hostDisplayName: resolveHostName(for: parsed.item.hostId),
                groupTitle: workspaceTitleByThreadKey[parsed.threadKey],
                filterQuery: trimmedFilter
            )
            return res.matched ? (parsed, res.titleIndices) : nil
        }
        if !filteredAttention.isEmpty {
            appendUnique(.attentionHeader(count: filteredAttention.count))
            for (parsed, indices) in filteredAttention {
                let ctx = projectNameByThreadKey[parsed.threadKey] ?? OrbitPathLogic.basename(parsed.item.agent.cwd)
                appendUnique(
                    .conversation(
                        makeConvModel(
                            parsed,
                            contextLabel: ctx,
                            isPinned: parsed.item.isPinned || parsed.item.agent.isPinned,
                            leadingIndent: 0,
                            projectId: projectIdByThreadKey[parsed.threadKey],
                            workspaceId: nil,
                            scopeKey: "__attention__",
                            sectionKind: .attention,
                            isGroupedChild: false,
                            matchedTitleIndices: indices
                        )
                    )
                )
            }
        }

        // 2. Pinned (Rust `pinned_order` SSOT from `sidebar.pinnedConversations`)
        let filteredPinned: [(ParsedConversation, [Int]?)] = pinnedItems.compactMap { parsed in
            guard isTextFiltering else { return (parsed, nil) }
            let projName = projectNameByThreadKey[parsed.threadKey] ?? OrbitPathLogic.basename(parsed.item.agent.cwd)
            let res = OrbitMacSidebarPresentation.matchConversation(
                parsed.item,
                title: parsed.title,
                projectName: projName,
                hostDisplayName: resolveHostName(for: parsed.item.hostId),
                groupTitle: workspaceTitleByThreadKey[parsed.threadKey],
                filterQuery: trimmedFilter
            )
            return res.matched ? (parsed, res.titleIndices) : nil
        }
        if !filteredPinned.isEmpty {
            appendUnique(.pinnedHeader(count: filteredPinned.count))
            let showProjectCtx = visibleProjects.count > 1
            for (parsed, indices) in filteredPinned {
                let ctx = showProjectCtx
                    ? (projectNameByThreadKey[parsed.threadKey] ?? OrbitPathLogic.basename(parsed.item.agent.cwd))
                    : nil
                appendUnique(
                    .conversation(
                        makeConvModel(
                            parsed,
                            contextLabel: ctx,
                            isPinned: true,
                            leadingIndent: 0,
                            projectId: projectIdByThreadKey[parsed.threadKey],
                            workspaceId: nil,
                            scopeKey: "__pinned__",
                            sectionKind: .pinned,
                            isGroupedChild: false,
                            matchedTitleIndices: indices
                        )
                    )
                )
            }
        }

        // 3. Projects section header + active filter banner
        let anyProjectExpanded = visibleProjects.contains { !isProjectCollapsed($0.project) }
        appendUnique(
            .projectsHeader(
                projectCount: visibleProjects.count,
                hasFilterActive: hasFilterActive,
                anyProjectExpanded: anyProjectExpanded
            )
        )
        if hasFilterActive {
            appendUnique(.filterBanner)
        }

        if visibleProjects.isEmpty {
            if isTextFiltering {
                if filteredAttention.isEmpty && filteredPinned.isEmpty {
                    appendUnique(.emptyFilterResults(query: trimmedFilter))
                }
            } else if bootIsReady {
                appendUnique(.emptyProjects(hasFilterActive: hasFilterActive))
            }
            return rows
        }

        let maxVisible = OrbitMacSidebarPresentation.maxVisibleConversationsPerProject
        var totalFilteredConversationMatches = filteredAttention.count + filteredPinned.count

        for parsedProject in visibleProjects {
            let project = parsedProject.project
            let host = hostsById[project.hostId]
            let hostName = host?.displayName ?? ""
            let projectScopeKey = project.scopeKey.isEmpty ? project.id : project.scopeKey

            // Apply manual ordering in `.manual` sort mode.
            let orderedUnclassified: [ParsedConversation] = sortMode == .manual
                ? OrbitMacSidebarPresentation.applyManualOrder(
                    parsedProject.unclassified,
                    orderedIds: threadManualOrder[projectScopeKey],
                    idOf: { $0.item.agent.agentId }
                )
                : parsedProject.unclassified

            // Filter curated workspaces and unclassified conversations when inline text filter is active.
            struct FilteredWorkspace {
                let parsed: ParsedWorkspace
                let members: [(ParsedConversation, [Int]?)]
            }
            let filteredWorkspaces: [FilteredWorkspace] = parsedProject.curatedWorkspaces.compactMap { parsedWs in
                let ws = parsedWs.workspace
                let wsScope = ws.scopeKey.isEmpty
                    ? OrbitMacSidebarPresentation.workspaceKey(hostId: project.hostId, workspaceId: ws.workspaceId)
                    : ws.scopeKey
                let orderedMembers = sortMode == .manual
                    ? OrbitMacSidebarPresentation.applyManualOrder(
                        parsedWs.visibleMembers,
                        orderedIds: threadManualOrder[wsScope],
                        idOf: { $0.item.agent.agentId }
                    )
                    : parsedWs.visibleMembers
                guard isTextFiltering else {
                    return FilteredWorkspace(parsed: parsedWs, members: orderedMembers.map { ($0, nil) })
                }
                let wsTitleMatched = OrbitSidebarFilterLogic.matchSidebarThread(
                    trimmedFilter: trimmedFilter,
                    effectiveTitle: ws.title,
                    projectName: project.name,
                    hostDisplayName: hostName,
                    hostId: project.hostId,
                    provider: nil,
                    providerLabel: nil,
                    branch: ws.gitBranch,
                    handle: nil,
                    groupTitle: ws.title
                ).matched

                let matchedUnpromotedMembers: [(ParsedConversation, [Int]?)] = orderedMembers.compactMap { member in
                    let res = OrbitMacSidebarPresentation.matchConversation(
                        member.item,
                        title: member.title,
                        projectName: project.name,
                        hostDisplayName: hostName,
                        groupTitle: ws.title,
                        filterQuery: trimmedFilter
                    )
                    return res.matched ? (member, res.titleIndices) : nil
                }

                // Also evaluate pinned / needs-attention members of this workspace so promoted-only
                // workspaces remain visible during search (`⌘⇧F`).
                let hasMatchedPromotedMember: Bool = {
                    guard matchedUnpromotedMembers.isEmpty && !wsTitleMatched else { return false }
                    return parsedWs.allMembers.contains { member in
                        guard promotedKeys.contains(member.threadKey) else { return false }
                        return OrbitMacSidebarPresentation.matchConversation(
                            member.item,
                            title: member.title,
                            projectName: project.name,
                            hostDisplayName: hostName,
                            groupTitle: ws.title,
                            filterQuery: trimmedFilter
                        ).matched
                    }
                }()

                guard wsTitleMatched || !matchedUnpromotedMembers.isEmpty || hasMatchedPromotedMember else {
                    return nil
                }
                let effectiveMembers: [(ParsedConversation, [Int]?)] = {
                    if !matchedUnpromotedMembers.isEmpty {
                        return matchedUnpromotedMembers
                    }
                    if wsTitleMatched {
                        return orderedMembers.map { ($0, nil) }
                    }
                    return []
                }()
                return FilteredWorkspace(parsed: parsedWs, members: effectiveMembers)
            }

            let filteredUnclassified: [(ParsedConversation, [Int]?)] = orderedUnclassified.compactMap { parsed in
                guard isTextFiltering else { return (parsed, nil) }
                let res = OrbitMacSidebarPresentation.matchConversation(
                    parsed.item,
                    title: parsed.title,
                    projectName: project.name,
                    hostDisplayName: hostName,
                    groupTitle: nil,
                    filterQuery: trimmedFilter
                )
                return res.matched ? (parsed, res.titleIndices) : nil
            }

            if isTextFiltering {
                let projectMatchCount = filteredUnclassified.count
                    + filteredWorkspaces.reduce(0) { $0 + max(1, $1.members.count) }
                guard projectMatchCount > 0 else { continue }
                totalFilteredConversationMatches += projectMatchCount
            }

            let isCreatingGroupHere = inlineCreateGroupTarget?.projectId == project.id
            let isCollapsed = (isTextFiltering || isCreatingGroupHere) ? false : isProjectCollapsed(project)
            let isHostDisconnected = multiHost && host?.connectionState == .disconnected
            let showHostName = host != nil && (multiHost || host?.isLocal == false)
            let collapsedBadge: OrbitMacCollapsedProjectBadge = isCollapsed
                ? OrbitMacSidebarPresentation.resolveCollapsedProjectBadge(
                    conversations: parsedProject.allVisible,
                    selectedHostId: selectedHostId,
                    selectedAgentId: selectedAgentId,
                    isConversationMode: isConversationMode,
                    isDraftNewSession: isDraftNewSession
                )
                : .none
            let collapsedHasSelectedChild = isCollapsed && isConversationMode && !isDraftNewSession
                && parsedProject.allVisible.contains { conv in
                    guard conv.hostId == selectedHostId && conv.agent.agentId == selectedAgentId else {
                        return false
                    }
                    let key = OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                    return !promotedKeys.contains(key)
                }

            let organizeStatus: FfiWorkspaceOrganizeStatus? = {
                let normPrimary = OrbitProjectMatcher.normalizeProjectPath(project.primaryCwd)
                let projectKey = "\(project.hostId)::\(normPrimary)"
                if let cached = organizeStatusByProjectKey[projectKey] {
                    return cached
                }
                guard let statusMap = hostDetailsById[project.hostId]?.workspaceOrganizeStatus else { return nil }
                if let direct = statusMap[project.primaryCwd] { return direct }
                return statusMap.values.first {
                    OrbitProjectMatcher.normalizeProjectPath($0.projectRoot) == normPrimary
                }
            }()
            let isOrganizing = organizeStatus?.phase == .running
            let runningCount = parsedProject.allVisible.reduce(into: 0) { acc, conv in
                if conv.agent.isRunningOrAsync { acc += 1 }
            }

            appendUnique(
                .projectHeader(
                    OrbitSidebarProjectHeaderModel(
                        projectId: project.id,
                        hostId: project.hostId,
                        name: project.name,
                        primaryCwd: project.primaryCwd,
                        pinnedProjectId: project.pinnedProjectId,
                        hostDisplayName: host?.displayName,
                        hostConnectionState: host?.connectionState,
                        showHostName: showHostName,
                        isHostDisconnected: isHostDisconnected,
                        isCollapsed: isCollapsed,
                        collapsedHasSelectedChild: collapsedHasSelectedChild,
                        collapsedBadge: collapsedBadge,
                        isLocalHost: host?.isLocal ?? true,
                        sshAlias: host?.sshAlias,
                        isGitRepo: project.isGitRepo,
                        isOrganizing: isOrganizing,
                        organizeStatusMessage: isOrganizing ? organizeStatus?.message : nil,
                        unclassifiedAgentIds: parsedProject.unclassified.map(\.item.agent.agentId),
                        activeConversationCount: parsedProject.allVisible.count,
                        runningConversationCount: runningCount,
                        sortOrderKey: project.sortOrderKey.isEmpty ? project.id : project.sortOrderKey,
                        canReorder: visibleProjects.count > 1 && !isTextFiltering
                    )
                )
            )

            guard !isCollapsed else { continue }

            if let groupTarget = inlineCreateGroupTarget, groupTarget.projectId == project.id {
                appendUnique(
                    .inlineCreateGroup(
                        projectId: groupTarget.projectId,
                        hostId: groupTarget.hostId,
                        projectRoot: groupTarget.projectRoot,
                        moveAgentId: groupTarget.moveAgentId
                    )
                )
            }

            let selectedUnclassifiedIdx = filteredUnclassified.firstIndex { parsed, _ in
                isConversationMode
                    && !isDraftNewSession
                    && selectedHostId == parsed.item.hostId
                    && selectedAgentId == parsed.item.agent.agentId
            } ?? -1
            let expandedMore = expandedMoreProjectIds.contains(project.id)
            let isExpandedAll = expandedMore || hasFilterActive || isTextFiltering || selectedUnclassifiedIdx >= maxVisible
            let visibleCount = isExpandedAll ? filteredUnclassified.count : min(filteredUnclassified.count, maxVisible)
            let hiddenCount = max(0, filteredUnclassified.count - maxVisible)

            if filteredWorkspaces.isEmpty && visibleCount == 0 && !isCreatingGroupHere {
                if hasFilterActive {
                    appendUnique(.projectEmptyFiltered(projectId: project.id))
                } else {
                    appendUnique(
                        .projectEmptyAction(
                            projectId: project.id,
                            hostId: project.hostId,
                            primaryCwd: project.primaryCwd
                        )
                    )
                }
                continue
            }

            for filteredWs in filteredWorkspaces {
                let ws = filteredWs.parsed.workspace
                let wsScope = ws.scopeKey.isEmpty
                    ? OrbitMacSidebarPresentation.workspaceKey(hostId: project.hostId, workspaceId: ws.workspaceId)
                    : ws.scopeKey
                // Force-expand curated workspaces while `.activeUnread` or inline text filter is active.
                let wsExpanded: Bool = {
                    if hasFilterActive || isTextFiltering {
                        return true
                    }
                    if let isWorkspaceExpanded {
                        return isWorkspaceExpanded(ws)
                    }
                    return !collapsedWorkspaceIds.contains(ws.workspaceId)
                }()
                let wsCollapsed = !wsExpanded
                let wsSelectedMember = wsCollapsed
                    && isConversationMode
                    && !isDraftNewSession
                    && ws.conversations.contains {
                        $0.hostId == selectedHostId && $0.agent.agentId == selectedAgentId
                    }
                let wsSignal = OrbitMacSidebarPresentation.resolveCuratedWorkspaceSignal(
                    workspace: ws,
                    selectedHostId: selectedHostId,
                    selectedAgentId: selectedAgentId,
                    isConversationMode: isConversationMode,
                    isDraftNewSession: isDraftNewSession
                )
                let visibleWsConvs = ws.conversations.filter { OrbitMacSidebarPresentation.isVisibleSidebarCard($0.agent) }
                let soleSubtitle: String? = visibleWsConvs.count == 1
                    ? OrbitWorkspaceNavigationLogic.soleMemberSubtitle(
                        workspaceTitle: ws.title,
                        soleMemberTitle: OrbitMacSidebarPresentation.effectiveTitle(for: visibleWsConvs[0].agent)
                    )
                    : nil
                let wsRunningCount = visibleWsConvs.reduce(into: 0) { acc, conv in
                    if conv.agent.isRunningOrAsync { acc += 1 }
                }

                appendUnique(
                    .workspaceHeader(
                        OrbitSidebarWorkspaceHeaderModel(
                            projectId: project.id,
                            workspaceId: ws.workspaceId,
                            title: ws.title,
                            peerCount: max(ws.peerCount, UInt32(visibleWsConvs.count)),
                            leadingIndent: 10,
                            isCollapsed: wsCollapsed,
                            collapsedHasSelectedMember: wsSelectedMember,
                            hostId: project.hostId,
                            cwd: ws.cwd,
                            gitBranch: ws.gitBranch,
                            isWorktree: ws.isWorktree,
                            isCurated: ws.isCurated,
                            isLocalHost: host?.isLocal ?? true,
                            sshAlias: host?.sshAlias,
                            hasConflict: ws.hasConflict,
                            signal: wsSignal,
                            soleMemberSubtitle: soleSubtitle,
                            activeMemberCount: visibleWsConvs.count,
                            runningMemberCount: wsRunningCount,
                            primaryAgentId: visibleWsConvs.first?.agent.agentId,
                            isProjectGitRepo: project.isGitRepo || ws.isWorktree,
                            scopeKey: wsScope
                        )
                    )
                )
                if !wsCollapsed {
                    if filteredWs.members.isEmpty {
                        let allPromoted = !visibleWsConvs.isEmpty && visibleWsConvs.allSatisfy { conv in
                            promotedKeys.contains(
                                OrbitMacSidebarPresentation.threadKey(hostId: conv.hostId, agentId: conv.agent.agentId)
                            )
                        }
                        appendUnique(
                            .workspaceEmptyHint(
                                projectId: project.id,
                                workspaceId: ws.workspaceId,
                                allMembersPromoted: allPromoted
                            )
                        )
                    } else {
                        for (member, indices) in filteredWs.members {
                            appendUnique(
                                .conversation(
                                    makeConvModel(
                                        member,
                                        contextLabel: nil,
                                        isPinned: false,
                                        leadingIndent: 14,
                                        projectId: project.id,
                                        workspaceId: ws.workspaceId,
                                        scopeKey: wsScope,
                                        sectionKind: .workspace,
                                        isGroupedChild: true,
                                        matchedTitleIndices: indices
                                    )
                                )
                            )
                        }
                    }
                }
            }

            for idx in 0..<visibleCount {
                let (parsed, indices) = filteredUnclassified[idx]
                appendUnique(
                    .conversation(
                        makeConvModel(
                            parsed,
                            contextLabel: nil,
                            isPinned: false,
                            leadingIndent: 0,
                            projectId: project.id,
                            workspaceId: nil,
                            scopeKey: projectScopeKey,
                            sectionKind: .unclassified,
                            isGroupedChild: false,
                            matchedTitleIndices: indices
                        )
                    )
                )
            }

            if !isTextFiltering {
                if hiddenCount > 0 && !isExpandedAll {
                    appendUnique(.projectShowMore(projectId: project.id, hiddenCount: hiddenCount))
                } else if hiddenCount > 0 && expandedMore && !hasFilterActive && selectedUnclassifiedIdx < maxVisible {
                    appendUnique(.projectShowLess(projectId: project.id))
                }
            }
        }

        if isTextFiltering && totalFilteredConversationMatches == 0 {
            appendUnique(.emptyFilterResults(query: trimmedFilter))
        }

        return rows
    }
}
