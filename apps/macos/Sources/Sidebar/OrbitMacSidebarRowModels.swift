import CoreGraphics
import Foundation

// MARK: - 120Hz Flat Virtualized Sidebar Row Models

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
