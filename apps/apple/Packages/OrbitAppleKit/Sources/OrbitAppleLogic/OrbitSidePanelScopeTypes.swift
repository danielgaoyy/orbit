import Foundation

// MARK: - Shared Per-Session Right Side Panel / Inspector Types (`docs/design/side-panel.md`)

/// Canonical inspector / right side-panel tab kinds shared across macOS, iPadOS, and iPhone Duo.
public enum OrbitSidePanelTabKind: String, Codable, Equatable, Hashable, Sendable {
    case review
    case files
    case fileViewer
    case terminal
    case subagent
    case peerSplit
    case sideQuestion
    case board
    case scripts
    case artifacts
    case browser
    case overview
}

/// Trigger origin for opening a side-panel tab (`docs/design/side-panel.md` §4).
public enum OrbitSidePanelOpenSource: String, Codable, Equatable, Hashable, Sendable {
    /// Explicit user click/shortcut — always opens panel, focuses tab, and clears `userDismissed`.
    case user
    /// Programmatic / background trigger — respects `userDismissed` and records unseen badge instead of forcing open.
    case auto
}

/// Stable scoped key identifying a single conversation's inspector state across the multi-host fleet.
public struct OrbitSessionScopeKey: Codable, Equatable, Hashable, Sendable {
    public static let draftAgentId: String = "__draft__"

    public let hostId: String
    public let agentId: String

    public init(hostId: String, agentId: String) {
        self.hostId = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.agentId = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func draft(hostId: String) -> OrbitSessionScopeKey {
        OrbitSessionScopeKey(hostId: hostId, agentId: draftAgentId)
    }

    public var isDraftScope: Bool {
        agentId == Self.draftAgentId
    }

    public var isValid: Bool {
        !hostId.isEmpty && !agentId.isEmpty
    }

    public var storageKey: String {
        "\(hostId)::\(agentId)"
    }
}

/// Single open tab inside a session's right side panel / inspector.
public struct OrbitSidePanelTab: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let kind: OrbitSidePanelTabKind
    public var title: String
    /// Optional target payload (file path, subagentId, terminalId, artifactId, etc.).
    public var targetId: String?
    public var isPinned: Bool
    /// Optional 1-based start line for File Viewer / Diff deep-link focus.
    public var focusLine: Int?
    /// Optional 1-based end line for range highlights.
    public var focusEndLine: Int?
    /// Optional 1-based column for symbol/search jumps.
    public var focusColumn: Int?
    /// Monotonic focus request nonce so repeated jumps to the same file/line re-scroll cleanly.
    public var focusNonce: UInt64
    /// Optional provider-native subagent identifier (for nested provider crew timelines).
    public var providerSubagentId: String?
    /// Optional root/parent agent identifier binding child subagent tabs to their parent scope.
    public var parentAgentId: String?
    /// Optional isolated thread key (e.g. per-invocation `/btw` side-question thread).
    public var threadKey: String?
    /// Explicit host identifier bound to this tab (`docs/design/side-panel.md` §3).
    public var hostId: String?
    /// Explicit workspace working directory bound to this tab.
    public var cwd: String?
    /// Optional parent host identifier when a subagent/peer spans hosts.
    public var parentHostId: String?

    public init(
        id: String,
        kind: OrbitSidePanelTabKind,
        title: String,
        targetId: String? = nil,
        isPinned: Bool = false,
        focusLine: Int? = nil,
        focusEndLine: Int? = nil,
        focusColumn: Int? = nil,
        focusNonce: UInt64 = 0,
        providerSubagentId: String? = nil,
        parentAgentId: String? = nil,
        threadKey: String? = nil,
        hostId: String? = nil,
        cwd: String? = nil,
        parentHostId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.targetId = targetId
        self.isPinned = isPinned
        self.focusLine = focusLine
        self.focusEndLine = focusEndLine
        self.focusColumn = focusColumn
        self.focusNonce = focusNonce
        self.providerSubagentId = providerSubagentId
        self.parentAgentId = parentAgentId
        self.threadKey = threadKey
        self.hostId = hostId
        self.cwd = cwd
        self.parentHostId = parentHostId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let kind = try container.decode(OrbitSidePanelTabKind.self, forKey: .kind)
        let title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        let targetId = try container.decodeIfPresent(String.self, forKey: .targetId)
        let isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        let focusLine = try container.decodeIfPresent(Int.self, forKey: .focusLine)
        let focusEndLine = try container.decodeIfPresent(Int.self, forKey: .focusEndLine)
        let focusColumn = try container.decodeIfPresent(Int.self, forKey: .focusColumn)
        let focusNonce = try container.decodeIfPresent(UInt64.self, forKey: .focusNonce) ?? 0
        let providerSubagentId = try container.decodeIfPresent(String.self, forKey: .providerSubagentId)
        let parentAgentId = try container.decodeIfPresent(String.self, forKey: .parentAgentId)
        let threadKey = try container.decodeIfPresent(String.self, forKey: .threadKey)
        let hostId = try container.decodeIfPresent(String.self, forKey: .hostId)
        let cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        let parentHostId = try container.decodeIfPresent(String.self, forKey: .parentHostId)
        self.init(
            id: id,
            kind: kind,
            title: title,
            targetId: targetId,
            isPinned: isPinned,
            focusLine: focusLine,
            focusEndLine: focusEndLine,
            focusColumn: focusColumn,
            focusNonce: focusNonce,
            providerSubagentId: providerSubagentId,
            parentAgentId: parentAgentId,
            threadKey: threadKey,
            hostId: hostId,
            cwd: cwd,
            parentHostId: parentHostId
        )
    }

    /// Returns a persistence-safe copy stripping transient line-jump cursors so relaunching
    /// never replays stale scroll-to-line jumps (`docs/design/side-panel.md` §1).
    public func sanitizedForPersistence() -> OrbitSidePanelTab {
        var copy = self
        copy.focusLine = nil
        copy.focusEndLine = nil
        copy.focusColumn = nil
        copy.focusNonce = 0
        return copy
    }
}

/// Persisted inspector state scoped strictly to one `(hostId, agentId)` session.
public struct OrbitSessionSidePanelState: Codable, Equatable, Sendable {
    public var isOpen: Bool
    public var tabs: [OrbitSidePanelTab]
    public var activeTabId: String?
    public var splitSecondaryTabId: String?
    public var width: Double
    public var lastAccessedMs: Int64
    public var userDismissed: Bool
    public var unseenTabIDs: Set<String>
    public var splitRatio: Double
    /// Most-recently-used tab IDs (front = most recent) for smart fallback on close.
    public var mruTabIds: [String]

    public init(
        isOpen: Bool = false,
        tabs: [OrbitSidePanelTab] = [],
        activeTabId: String? = nil,
        splitSecondaryTabId: String? = nil,
        width: Double = OrbitSidePanelScopeModel.defaultWidth,
        lastAccessedMs: Int64 = 0,
        userDismissed: Bool = false,
        unseenTabIDs: Set<String> = [],
        splitRatio: Double = OrbitSidePanelScopeModel.defaultSplitRatio,
        mruTabIds: [String] = []
    ) {
        self.isOpen = isOpen
        self.tabs = tabs
        self.activeTabId = activeTabId
        self.splitSecondaryTabId = splitSecondaryTabId
        self.width = OrbitSidePanelScopeModel.clampWidth(width)
        self.lastAccessedMs = lastAccessedMs
        self.userDismissed = userDismissed
        self.unseenTabIDs = unseenTabIDs
        self.splitRatio = OrbitSidePanelScopeModel.clampSplitRatio(splitRatio)
        self.mruTabIds = mruTabIds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let isOpen = try container.decodeIfPresent(Bool.self, forKey: .isOpen) ?? false
        let tabs = try container.decodeIfPresent([OrbitSidePanelTab].self, forKey: .tabs) ?? []
        let activeTabId = try container.decodeIfPresent(String.self, forKey: .activeTabId)
        let splitSecondaryTabId = try container.decodeIfPresent(String.self, forKey: .splitSecondaryTabId)
        let width = try container.decodeIfPresent(Double.self, forKey: .width) ?? OrbitSidePanelScopeModel.defaultWidth
        let lastAccessedMs = try container.decodeIfPresent(Int64.self, forKey: .lastAccessedMs) ?? 0
        let userDismissed = try container.decodeIfPresent(Bool.self, forKey: .userDismissed) ?? false
        let unseenTabIDs = try container.decodeIfPresent(Set<String>.self, forKey: .unseenTabIDs) ?? []
        let splitRatio = try container.decodeIfPresent(Double.self, forKey: .splitRatio) ?? OrbitSidePanelScopeModel.defaultSplitRatio
        let mruTabIds = try container.decodeIfPresent([String].self, forKey: .mruTabIds) ?? []
        self.init(
            isOpen: isOpen,
            tabs: tabs,
            activeTabId: activeTabId,
            splitSecondaryTabId: splitSecondaryTabId,
            width: width,
            lastAccessedMs: lastAccessedMs,
            userDismissed: userDismissed,
            unseenTabIDs: unseenTabIDs,
            splitRatio: splitRatio,
            mruTabIds: mruTabIds
        )
    }

    public func sanitizedForPersistence() -> OrbitSessionSidePanelState {
        var copy = self
        copy.tabs = tabs.map { $0.sanitizedForPersistence() }
        return copy
    }

    public var activeTab: OrbitSidePanelTab? {
        guard let activeTabId else { return tabs.first }
        return tabs.first(where: { $0.id == activeTabId }) ?? tabs.first
    }

    public var splitSecondaryTab: OrbitSidePanelTab? {
        guard let splitSecondaryTabId else { return nil }
        return tabs.first(where: { $0.id == splitSecondaryTabId })
    }
}

/// Alias matching design-system terminology (`OrbitSidePanelScopeState` == `OrbitSessionSidePanelState`).
public typealias OrbitSidePanelScopeState = OrbitSessionSidePanelState
