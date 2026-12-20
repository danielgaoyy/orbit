import Foundation

// MARK: - Shared Per-Session Right Side Panel / Inspector State (`docs/design/side-panel.md`)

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

/// Pure, bounded LRU (`maxScopes = 100`) state machine enforcing `docs/design/side-panel.md`:
/// - Zero state bleed across `(hostId, agentId)` sessions
/// - Width clamping (`minWidth`..`maxWidth`, optionally clamped against viewport width)
/// - Dual-split ratio clamping (`0.25`..`0.75`)
/// - Deterministic recently-closed tab restoration (`⌘⇧T`) per session with dead-target pruning
/// - Auto-open dismissal guard & unseen-tab badge tracking
/// - Draft-to-session promotion & optimistic agent ID remapping
/// - LRU eviction preserving active scope
public struct OrbitSidePanelScopeModel: Codable, Equatable, Sendable {
    public static let maxScopes: Int = 100
    public static let maxClosedHistoryPerScope: Int = 20
    public static let minWidth: Double = 320
    public static let maxWidth: Double = 1400
    public static let defaultWidth: Double = 460
    public static let minSplitRatio: Double = 0.25
    public static let maxSplitRatio: Double = 0.75
    public static let defaultSplitRatio: Double = 0.5

    /// Global persisted inspector width shared across sessions (`docs/design/side-panel.md` §1).
    public private(set) var panelWidth: Double
    public private(set) var scopes: [OrbitSessionScopeKey: OrbitSessionSidePanelState]
    private var closedTabsByScope: [OrbitSessionScopeKey: [OrbitSidePanelTab]]

    public init(
        scopes: [OrbitSessionScopeKey: OrbitSessionSidePanelState] = [:],
        closedTabsByScope: [OrbitSessionScopeKey: [OrbitSidePanelTab]] = [:],
        panelWidth: Double = OrbitSidePanelScopeModel.defaultWidth
    ) {
        self.scopes = scopes
        self.closedTabsByScope = closedTabsByScope
        self.panelWidth = Self.clampWidth(panelWidth)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let scopes = try container.decodeIfPresent([OrbitSessionScopeKey: OrbitSessionSidePanelState].self, forKey: .scopes) ?? [:]
        let closedTabsByScope = try container.decodeIfPresent([OrbitSessionScopeKey: [OrbitSidePanelTab]].self, forKey: .closedTabsByScope) ?? [:]
        let decodedWidth = try container.decodeIfPresent(Double.self, forKey: .panelWidth)
            ?? scopes.values.max(by: { $0.lastAccessedMs < $1.lastAccessedMs })?.width
            ?? Self.defaultWidth
        self.init(scopes: scopes, closedTabsByScope: closedTabsByScope, panelWidth: decodedWidth)
    }

    public func sanitizedForPersistence() -> OrbitSidePanelScopeModel {
        let cleanScopes = scopes.mapValues { $0.sanitizedForPersistence() }
        let cleanClosed = closedTabsByScope.mapValues { tabs in
            tabs.map { $0.sanitizedForPersistence() }
        }
        return OrbitSidePanelScopeModel(
            scopes: cleanScopes,
            closedTabsByScope: cleanClosed,
            panelWidth: panelWidth
        )
    }

    public static func clampWidth(_ proposed: Double, viewportWidth: Double? = nil) -> Double {
        let safe = proposed.isFinite ? proposed : defaultWidth
        let upperBound: Double
        if let viewportWidth, viewportWidth.isFinite, viewportWidth > 0 {
            // Keep at least 360pt for the conversation stage on desktop.
            upperBound = max(minWidth, min(maxWidth, viewportWidth - 360))
        } else {
            upperBound = maxWidth
        }
        return min(max(safe, minWidth), upperBound)
    }

    public static func clampSplitRatio(_ proposed: Double) -> Double {
        let safe = proposed.isFinite ? proposed : defaultSplitRatio
        return min(max(safe, minSplitRatio), maxSplitRatio)
    }

    public func state(for scope: OrbitSessionScopeKey) -> OrbitSessionSidePanelState {
        scopes[scope] ?? OrbitSessionSidePanelState()
    }

    public mutating func touch(_ scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid else { return }
        if var existing = scopes[scope] {
            existing.lastAccessedMs = nowMs
            scopes[scope] = existing
        }
    }

    /// Opens (or activates if an identical tab ID already exists) a tab strictly inside `scope`.
    /// When `source == .auto` and `userDismissed == true` while closed, adds the tab in the
    /// background and records its ID in `unseenTabIDs` instead of forcing the panel open.
    public mutating func openTab(
        _ tab: OrbitSidePanelTab,
        in scope: OrbitSessionScopeKey,
        nowMs: Int64,
        source: OrbitSidePanelOpenSource = .user,
        activate: Bool = true
    ) {
        guard scope.isValid else { return }
        var state = scopes[scope] ?? OrbitSessionSidePanelState(lastAccessedMs: nowMs)
        let wasOpen = state.isOpen
        if let idx = state.tabs.firstIndex(where: { $0.id == tab.id }) {
            state.tabs[idx].title = tab.title
            state.tabs[idx].targetId = tab.targetId
            if tab.isPinned {
                state.tabs[idx].isPinned = true
            }
            if tab.focusLine != nil || tab.focusEndLine != nil || tab.focusColumn != nil || tab.focusNonce != 0 {
                state.tabs[idx].focusLine = tab.focusLine
                state.tabs[idx].focusEndLine = tab.focusEndLine
                state.tabs[idx].focusColumn = tab.focusColumn
                state.tabs[idx].focusNonce = tab.focusNonce
            }
            if let providerSubagentId = tab.providerSubagentId {
                state.tabs[idx].providerSubagentId = providerSubagentId
            }
            if let parentAgentId = tab.parentAgentId {
                state.tabs[idx].parentAgentId = parentAgentId
            }
            if let threadKey = tab.threadKey {
                state.tabs[idx].threadKey = threadKey
            }
            if let hostId = tab.hostId {
                state.tabs[idx].hostId = hostId
            }
            if let cwd = tab.cwd {
                state.tabs[idx].cwd = cwd
            }
            if let parentHostId = tab.parentHostId {
                state.tabs[idx].parentHostId = parentHostId
            }
        } else {
            var enriched = tab
            if enriched.hostId == nil {
                enriched.hostId = scope.hostId
            }
            if enriched.isPinned {
                let firstUnpinned = state.tabs.firstIndex(where: { !$0.isPinned }) ?? state.tabs.count
                state.tabs.insert(enriched, at: firstUnpinned)
            } else {
                state.tabs.append(enriched)
            }
        }

        switch source {
        case .user:
            state.isOpen = true
            state.userDismissed = false
            if activate || state.activeTabId == nil {
                state.activeTabId = tab.id
                state.unseenTabIDs.removeAll()
                Self.recordMru(tabId: tab.id, in: &state)
            } else if !wasOpen {
                state.unseenTabIDs.removeAll()
            }
        case .auto:
            if state.isOpen {
                if state.activeTabId == nil && activate {
                    state.activeTabId = tab.id
                    state.unseenTabIDs.remove(tab.id)
                    Self.recordMru(tabId: tab.id, in: &state)
                } else if state.activeTabId != tab.id {
                    state.unseenTabIDs.insert(tab.id)
                }
            } else if state.userDismissed {
                state.unseenTabIDs.insert(tab.id)
                if state.activeTabId == nil {
                    state.activeTabId = tab.id
                }
            } else {
                state.isOpen = true
                if activate || state.activeTabId == nil {
                    state.activeTabId = tab.id
                    Self.recordMru(tabId: tab.id, in: &state)
                }
                state.unseenTabIDs.removeAll()
            }
        }

        if state.splitSecondaryTabId == state.activeTabId {
            state.splitSecondaryTabId = nil
        }

        state.lastAccessedMs = nowMs
        scopes[scope] = state
        evictIfNeeded(protecting: scope)
    }

    public mutating func setOpen(_ isOpen: Bool, in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid else { return }
        var state = scopes[scope] ?? OrbitSessionSidePanelState(lastAccessedMs: nowMs)
        state.isOpen = isOpen
        if isOpen {
            state.userDismissed = false
            state.unseenTabIDs.removeAll()
        } else {
            state.userDismissed = true
        }
        if state.splitSecondaryTabId == state.activeTabId {
            state.splitSecondaryTabId = nil
        }

        state.lastAccessedMs = nowMs
        scopes[scope] = state
        evictIfNeeded(protecting: scope)
    }

    public mutating func toggleOpen(in scope: OrbitSessionScopeKey, nowMs: Int64) {
        let currentlyOpen = state(for: scope).isOpen
        setOpen(!currentlyOpen, in: scope, nowMs: nowMs)
    }

    public mutating func markAllTabsSeen(in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid, var state = scopes[scope], !state.unseenTabIDs.isEmpty else { return }
        state.unseenTabIDs.removeAll()
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    public mutating func selectTab(id tabId: String, in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid, var state = scopes[scope] else { return }
        guard state.tabs.contains(where: { $0.id == tabId }) else { return }
        let wasOpen = state.isOpen
        state.activeTabId = tabId
        state.isOpen = true
        state.userDismissed = false
        Self.recordMru(tabId: tabId, in: &state)
        if !wasOpen {
            state.unseenTabIDs.removeAll()
        } else {
            state.unseenTabIDs.remove(tabId)
        }
        if state.splitSecondaryTabId == state.activeTabId {
            state.splitSecondaryTabId = nil
        }
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    public mutating func closeTab(id tabId: String, in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid, var state = scopes[scope] else { return }
        guard let idx = state.tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let removed = state.tabs.remove(at: idx)
        state.unseenTabIDs.remove(tabId)
        state.mruTabIds.removeAll(where: { $0 == tabId })
        pushClosedHistory(removed, in: scope)

        if state.splitSecondaryTabId == tabId {
            state.splitSecondaryTabId = nil
        }
        if state.activeTabId == tabId {
            if state.tabs.isEmpty {
                state.activeTabId = nil
                state.isOpen = false
                state.userDismissed = true
            } else if let mruCandidate = state.mruTabIds.first(where: { id in state.tabs.contains(where: { $0.id == id }) }) {
                state.activeTabId = mruCandidate
            } else {
                let nextIdx = min(idx, state.tabs.count - 1)
                state.activeTabId = state.tabs[nextIdx].id
            }
        }
        if state.splitSecondaryTabId == state.activeTabId {
            state.splitSecondaryTabId = nil
        }
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    public mutating func togglePinTab(id tabId: String, in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid, let state = scopes[scope],
              let tab = state.tabs.first(where: { $0.id == tabId }) else { return }
        setTabPinned(!tab.isPinned, id: tabId, in: scope, nowMs: nowMs)
    }

    public mutating func setTabPinned(_ pinned: Bool, id tabId: String, in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid, var state = scopes[scope],
              let idx = state.tabs.firstIndex(where: { $0.id == tabId }) else { return }
        guard state.tabs[idx].isPinned != pinned else { return }
        var tab = state.tabs.remove(at: idx)
        tab.isPinned = pinned
        if pinned {
            let insertIdx = state.tabs.firstIndex(where: { !$0.isPinned }) ?? state.tabs.count
            state.tabs.insert(tab, at: insertIdx)
        } else {
            let insertIdx = state.tabs.firstIndex(where: { !$0.isPinned }) ?? state.tabs.count
            state.tabs.insert(tab, at: insertIdx)
        }
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    public mutating func closeOtherTabs(keepingId tabId: String, in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid, var state = scopes[scope],
              state.tabs.contains(where: { $0.id == tabId }) else { return }
        let toRemove = state.tabs.filter { $0.id != tabId && !$0.isPinned }
        guard !toRemove.isEmpty else { return }
        let removedIds = Set(toRemove.map(\.id))
        for tab in toRemove {
            pushClosedHistory(tab, in: scope)
        }
        state.tabs.removeAll { removedIds.contains($0.id) }
        state.unseenTabIDs.subtract(removedIds)
        state.mruTabIds.removeAll { removedIds.contains($0) }
        state.activeTabId = tabId
        Self.recordMru(tabId: tabId, in: &state)
        if let splitId = state.splitSecondaryTabId, removedIds.contains(splitId) || splitId == tabId {
            state.splitSecondaryTabId = nil
        }
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    public mutating func closeTabsToRight(ofId tabId: String, in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid, var state = scopes[scope],
              let pivot = state.tabs.firstIndex(where: { $0.id == tabId }),
              pivot + 1 < state.tabs.count else { return }
        let toRemove = state.tabs[(pivot + 1)...].filter { !$0.isPinned }
        guard !toRemove.isEmpty else { return }
        let removedIds = Set(toRemove.map(\.id))
        for tab in toRemove {
            pushClosedHistory(tab, in: scope)
        }
        state.tabs.removeAll { removedIds.contains($0.id) }
        state.unseenTabIDs.subtract(removedIds)
        state.mruTabIds.removeAll { removedIds.contains($0) }
        if let activeId = state.activeTabId, removedIds.contains(activeId) {
            state.activeTabId = tabId
            Self.recordMru(tabId: tabId, in: &state)
        }
        if let splitId = state.splitSecondaryTabId, removedIds.contains(splitId) || splitId == state.activeTabId {
            state.splitSecondaryTabId = nil
        }
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    public mutating func closeAllUnpinnedTabs(in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid, var state = scopes[scope] else { return }
        let toRemove = state.tabs.filter { !$0.isPinned }
        guard !toRemove.isEmpty else { return }
        let removedIds = Set(toRemove.map(\.id))
        for tab in toRemove {
            pushClosedHistory(tab, in: scope)
        }
        state.tabs.removeAll { removedIds.contains($0.id) }
        state.unseenTabIDs.subtract(removedIds)
        state.mruTabIds.removeAll { removedIds.contains($0) }
        if let splitId = state.splitSecondaryTabId, removedIds.contains(splitId) {
            state.splitSecondaryTabId = nil
        }
        if state.tabs.isEmpty {
            state.activeTabId = nil
            state.isOpen = false
            state.userDismissed = true
        } else if let activeId = state.activeTabId, removedIds.contains(activeId) {
            state.activeTabId = state.mruTabIds.first(where: { id in state.tabs.contains(where: { $0.id == id }) })
                ?? state.tabs.first?.id
        }
        if state.splitSecondaryTabId == state.activeTabId {
            state.splitSecondaryTabId = nil
        }
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    @discardableResult
    public mutating func stepActiveTab(delta: Int, in scope: OrbitSessionScopeKey, nowMs: Int64) -> OrbitSidePanelTab? {
        guard scope.isValid, var state = scopes[scope], state.tabs.count > 1 else { return nil }
        let currentIdx = state.activeTabId.flatMap { activeId in
            state.tabs.firstIndex(where: { $0.id == activeId })
        } ?? 0
        let count = state.tabs.count
        let nextIdx = ((currentIdx + delta) % count + count) % count
        let nextTab = state.tabs[nextIdx]
        state.activeTabId = nextTab.id
        state.isOpen = true
        state.userDismissed = false
        state.unseenTabIDs.remove(nextTab.id)
        Self.recordMru(tabId: nextTab.id, in: &state)
        if state.splitSecondaryTabId == state.activeTabId {
            state.splitSecondaryTabId = nil
        }
        state.lastAccessedMs = nowMs
        scopes[scope] = state
        return nextTab
    }

    private mutating func pushClosedHistory(_ tab: OrbitSidePanelTab, in scope: OrbitSessionScopeKey) {
        var history = closedTabsByScope[scope] ?? []
        history.append(tab)
        if history.count > Self.maxClosedHistoryPerScope {
            history.removeFirst(history.count - Self.maxClosedHistoryPerScope)
        }
        closedTabsByScope[scope] = history
    }

    private static func recordMru(tabId: String, in state: inout OrbitSessionSidePanelState) {
        state.mruTabIds.removeAll(where: { $0 == tabId })
        state.mruTabIds.insert(tabId, at: 0)
        if state.mruTabIds.count > 32 {
            state.mruTabIds.removeLast(state.mruTabIds.count - 32)
        }
    }

    /// Reopens the most recently closed valid tab in `scope` (`⌘⇧T`), skipping and pruning any
    /// entries for which `isTargetAlive` returns `false`.
    @discardableResult
    public mutating func reopenLastClosedTab(
        in scope: OrbitSessionScopeKey,
        nowMs: Int64,
        isTargetAlive: ((OrbitSidePanelTab) -> Bool)? = nil
    ) -> OrbitSidePanelTab? {
        guard scope.isValid, var history = closedTabsByScope[scope] else {
            return nil
        }
        var restored: OrbitSidePanelTab?
        while let candidate = history.popLast() {
            if let isTargetAlive, !isTargetAlive(candidate) {
                continue
            }
            restored = candidate
            break
        }
        if history.isEmpty {
            closedTabsByScope.removeValue(forKey: scope)
        } else {
            closedTabsByScope[scope] = history
        }
        guard let restored else { return nil }
        openTab(restored, in: scope, nowMs: nowMs, source: .user)
        return restored
    }

    /// Reorders `sourceId` before or after `targetId` strictly within `scope`.
    public mutating func reorderTabs(
        sourceId: String,
        targetId: String,
        insertAfter: Bool,
        in scope: OrbitSessionScopeKey,
        nowMs: Int64
    ) {
        guard scope.isValid,
              sourceId != targetId,
              var state = scopes[scope],
              let sourceIndex = state.tabs.firstIndex(where: { $0.id == sourceId }),
              state.tabs.contains(where: { $0.id == targetId }) else {
            return
        }
        let moved = state.tabs.remove(at: sourceIndex)
        guard let targetIndex = state.tabs.firstIndex(where: { $0.id == targetId }) else {
            state.tabs.insert(moved, at: min(sourceIndex, state.tabs.count))
            return
        }
        let rawDestination = insertAfter ? (targetIndex + 1) : targetIndex
        let clampedDestination: Int
        if moved.isPinned {
            let maxPinnedIndex = state.tabs.firstIndex(where: { !$0.isPinned }) ?? state.tabs.count
            clampedDestination = min(max(0, rawDestination), maxPinnedIndex)
        } else {
            let minUnpinnedIndex = state.tabs.lastIndex(where: { $0.isPinned }).map { $0 + 1 } ?? 0
            clampedDestination = min(max(minUnpinnedIndex, rawDestination), state.tabs.count)
        }
        state.tabs.insert(moved, at: clampedDestination)
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    public mutating func setSplitSecondaryTab(
        id tabId: String?,
        in scope: OrbitSessionScopeKey,
        nowMs: Int64
    ) {
        guard scope.isValid, var state = scopes[scope] else { return }
        if let tabId {
            guard state.tabs.contains(where: { $0.id == tabId }), tabId != state.activeTabId else {
                return
            }
            state.splitSecondaryTabId = tabId
        } else {
            state.splitSecondaryTabId = nil
        }
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    public mutating func setSplitRatio(
        _ ratio: Double,
        in scope: OrbitSessionScopeKey,
        nowMs: Int64
    ) {
        guard scope.isValid else { return }
        var state = scopes[scope] ?? OrbitSessionSidePanelState(lastAccessedMs: nowMs)
        state.splitRatio = Self.clampSplitRatio(ratio)
        if state.splitSecondaryTabId == state.activeTabId {
            state.splitSecondaryTabId = nil
        }

        state.lastAccessedMs = nowMs
        scopes[scope] = state
        evictIfNeeded(protecting: scope)
    }

    public mutating func setWidth(
        _ width: Double,
        viewportWidth: Double? = nil,
        in scope: OrbitSessionScopeKey? = nil,
        nowMs: Int64
    ) {
        let clamped = Self.clampWidth(width, viewportWidth: viewportWidth)
        panelWidth = clamped
        guard let scope, scope.isValid else { return }
        var state = scopes[scope] ?? OrbitSessionSidePanelState(lastAccessedMs: nowMs)
        state.width = clamped
        if state.splitSecondaryTabId == state.activeTabId {
            state.splitSecondaryTabId = nil
        }

        state.lastAccessedMs = nowMs
        scopes[scope] = state
        evictIfNeeded(protecting: scope)
    }

    /// Promotes a draft composer's side-panel state (`hostId::__draft__`) directly onto a newly
    /// created session (`hostId::toAgentId`) and removes the temporary draft scope.
    /// When `newCwd` is provided (e.g. isolated git worktree session creation), workspace-scoped
    /// tabs (`.files`, `.review`, `.terminal`, and relative `.fileViewer` tabs) retarget their
    /// `cwd` to `newCwd` while preserving trailing whitespace on non-blank POSIX paths.
    public mutating func promoteDraftScope(
        hostId: String,
        toAgentId: String,
        nowMs: Int64,
        newCwd: String? = nil
    ) {
        let draftScope = OrbitSessionScopeKey.draft(hostId: hostId)
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: toAgentId)
        guard draftScope.isValid, targetScope.isValid, draftScope != targetScope else { return }

        let resolvedNewCwd: String? = {
            guard let newCwd, !newCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return newCwd
        }()

        if var draftState = scopes.removeValue(forKey: draftScope) {
            draftState.tabs = draftState.tabs.map { tab in
                Self.promoteDraftTab(tab, toAgentId: targetScope.agentId, newCwd: resolvedNewCwd)
            }
            draftState.lastAccessedMs = nowMs
            scopes[targetScope] = draftState
        }
        if let draftClosed = closedTabsByScope.removeValue(forKey: draftScope) {
            closedTabsByScope[targetScope] = draftClosed.map { tab in
                Self.promoteDraftTab(tab, toAgentId: targetScope.agentId, newCwd: resolvedNewCwd)
            }
        }
        evictIfNeeded(protecting: targetScope)
    }

    private static func promoteDraftTab(
        _ tab: OrbitSidePanelTab,
        toAgentId: String,
        newCwd: String?
    ) -> OrbitSidePanelTab {
        var updated = tab
        if updated.parentAgentId == OrbitSessionScopeKey.draftAgentId {
            updated.parentAgentId = toAgentId
        }
        if let newCwd {
            switch updated.kind {
            case .files, .review, .terminal:
                updated.cwd = newCwd
            case .fileViewer:
                if let target = updated.targetId, !target.isEmpty {
                    if !isAbsoluteFilePath(target) {
                        updated.cwd = newCwd
                    }
                } else {
                    updated.cwd = newCwd
                }
            default:
                break
            }
        }
        return updated
    }

    private static func isAbsoluteFilePath(_ path: String) -> Bool {
        if path.hasPrefix("/") || path.hasPrefix("~/") || path == "~" || path.hasPrefix("\\\\") {
            return true
        }
        let utf8 = Array(path.utf8.prefix(3))
        if utf8.count == 3,
           ((utf8[0] >= 0x41 && utf8[0] <= 0x5A) || (utf8[0] >= 0x61 && utf8[0] <= 0x7A)),
           utf8[1] == 0x3A,
           (utf8[2] == 0x2F || utf8[2] == 0x5C) {
            return true
        }
        return false
    }

    /// Remaps an optimistic session key (`opt_*`) to its authoritative daemon agent ID across
    /// stored scopes, closed-tab stacks, and subagent/peer tab metadata.
    public mutating func remapOptimisticScope(
        hostId: String,
        oldAgentId: String,
        newAgentId: String,
        nowMs: Int64
    ) {
        let oldScope = OrbitSessionScopeKey(hostId: hostId, agentId: oldAgentId)
        let newScope = OrbitSessionScopeKey(hostId: hostId, agentId: newAgentId)
        guard oldScope.isValid, newScope.isValid, oldScope != newScope else { return }

        if var existingState = scopes.removeValue(forKey: oldScope) {
            existingState.lastAccessedMs = nowMs
            scopes[newScope] = existingState
        }
        if let existingClosed = closedTabsByScope.removeValue(forKey: oldScope) {
            closedTabsByScope[newScope] = existingClosed
        }

        let cleanOld = oldScope.agentId
        let cleanNew = newScope.agentId
        for scopeKey in Array(scopes.keys) where scopeKey.hostId == oldScope.hostId {
            guard var state = scopes[scopeKey] else { continue }
            var changed = false
            var idRemap: [String: String] = [:]
            for idx in state.tabs.indices {
                let original = state.tabs[idx]
                let remapped = Self.remapTab(original, oldAgentId: cleanOld, newAgentId: cleanNew)
                if remapped != original {
                    state.tabs[idx] = remapped
                    if remapped.id != original.id {
                        idRemap[original.id] = remapped.id
                    }
                    changed = true
                }
            }
            if !idRemap.isEmpty {
                if let activeId = state.activeTabId, let mapped = idRemap[activeId] {
                    state.activeTabId = mapped
                }
                if let splitId = state.splitSecondaryTabId, let mapped = idRemap[splitId] {
                    state.splitSecondaryTabId = mapped
                }
                if !state.unseenTabIDs.isEmpty {
                    state.unseenTabIDs = Set(state.unseenTabIDs.map { idRemap[$0] ?? $0 })
                }
            }
            if changed || !state.mruTabIds.isEmpty {
                let liveTabIds = Set(state.tabs.map(\.id))
                var seenMru = Set<String>()
                let cleanedMru = state.mruTabIds.compactMap { rawId -> String? in
                    let mapped = idRemap[rawId] ?? rawId
                    guard liveTabIds.contains(mapped), seenMru.insert(mapped).inserted else {
                        return nil
                    }
                    return mapped
                }
                if cleanedMru != state.mruTabIds {
                    state.mruTabIds = cleanedMru
                    changed = true
                }
            }
            if changed {
                state.lastAccessedMs = nowMs
                scopes[scopeKey] = state
            }
        }

        for scopeKey in Array(closedTabsByScope.keys) where scopeKey.hostId == oldScope.hostId {
            guard let closed = closedTabsByScope[scopeKey] else { continue }
            closedTabsByScope[scopeKey] = closed.map {
                Self.remapTab($0, oldAgentId: cleanOld, newAgentId: cleanNew)
            }
        }

        evictIfNeeded(protecting: newScope)
    }

    public mutating func removeScope(_ scope: OrbitSessionScopeKey) {
        scopes.removeValue(forKey: scope)
        closedTabsByScope.removeValue(forKey: scope)
    }

    /// Drops an archived or deleted session scope and prunes any referencing subagent/peer tabs
    /// from remaining scopes so dead targets never linger.
    public mutating func dropScope(_ scope: OrbitSessionScopeKey, nowMs: Int64) {
        removeScope(scope)
        if scope.isValid && !scope.isDraftScope {
            removeSubagentTabs(hostId: scope.hostId, agentId: scope.agentId, nowMs: nowMs)
        }
    }

    /// Prunes subagent/peer tabs referencing `(hostId, agentId)` from all cached scopes and closed
    /// history stacks, normalizing split/active selection without marking `userDismissed`.
    public mutating func removeSubagentTabs(hostId: String, agentId: String, nowMs: Int64) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanAgent.isEmpty else { return }

        let compositeTarget = "\(cleanHost)::\(cleanAgent)"
        let matchesTarget: (OrbitSidePanelTab, OrbitSessionScopeKey) -> Bool = { tab, scope in
            guard tab.kind == .subagent || tab.kind == .peerSplit else { return false }
            if tab.targetId == compositeTarget {
                return true
            }
            let effectiveTabHost: String = {
                if let explicit = tab.hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !explicit.isEmpty {
                    return explicit
                }
                return scope.hostId
            }()
            if effectiveTabHost == cleanHost {
                if tab.targetId == cleanAgent || tab.providerSubagentId == cleanAgent {
                    return true
                }
                if tab.id == "subagent:\(cleanAgent)" || tab.id == "peer:\(cleanAgent)" {
                    return true
                }
            }
            return false
        }

        for scopeKey in Array(scopes.keys) {
            guard var state = scopes[scopeKey] else { continue }
            let removedIds = Set(state.tabs.filter { matchesTarget($0, scopeKey) }.map(\.id))
            guard !removedIds.isEmpty else { continue }

            let previousActiveIdx = state.activeTabId.flatMap { activeId in
                state.tabs.firstIndex(where: { $0.id == activeId })
            }
            state.tabs.removeAll { removedIds.contains($0.id) }
            let liveIds = Set(state.tabs.map(\.id))
            state.unseenTabIDs.subtract(removedIds)
            state.mruTabIds.removeAll { removedIds.contains($0) || !liveIds.contains($0) }

            if let splitId = state.splitSecondaryTabId, removedIds.contains(splitId) {
                state.splitSecondaryTabId = nil
            }
            if let activeId = state.activeTabId, removedIds.contains(activeId) {
                if state.tabs.isEmpty {
                    state.activeTabId = nil
                    state.isOpen = false
                } else {
                    let nextIdx = min(previousActiveIdx ?? 0, state.tabs.count - 1)
                    state.activeTabId = state.tabs[nextIdx].id
                }
            }
            if let splitId = state.splitSecondaryTabId, splitId == state.activeTabId {
                state.splitSecondaryTabId = nil
            }
            state.lastAccessedMs = nowMs
            scopes[scopeKey] = state
        }

        for scopeKey in Array(closedTabsByScope.keys) {
            guard var closed = closedTabsByScope[scopeKey] else { continue }
            let before = closed.count
            closed.removeAll { matchesTarget($0, scopeKey) }
            if closed.count != before {
                if closed.isEmpty {
                    closedTabsByScope.removeValue(forKey: scopeKey)
                } else {
                    closedTabsByScope[scopeKey] = closed
                }
            }
        }
    }

    private static func remapTab(
        _ tab: OrbitSidePanelTab,
        oldAgentId: String,
        newAgentId: String
    ) -> OrbitSidePanelTab {
        var nextId = tab.id
        var nextTarget = tab.targetId
        var nextParent = tab.parentAgentId
        var nextProviderSubagent = tab.providerSubagentId

        if nextParent == oldAgentId {
            nextParent = newAgentId
        }
        if tab.kind == .subagent || tab.kind == .peerSplit {
            if nextTarget == oldAgentId {
                nextTarget = newAgentId
            }
            if nextProviderSubagent == oldAgentId {
                nextProviderSubagent = newAgentId
            }
            if nextId == oldAgentId {
                nextId = newAgentId
            } else if nextId.hasSuffix(":\(oldAgentId)") {
                let prefix = nextId.dropLast(oldAgentId.count)
                nextId = "\(prefix)\(newAgentId)"
            }
        }

        return OrbitSidePanelTab(
            id: nextId,
            kind: tab.kind,
            title: tab.title,
            targetId: nextTarget,
            isPinned: tab.isPinned,
            focusLine: tab.focusLine,
            focusEndLine: tab.focusEndLine,
            focusColumn: tab.focusColumn,
            focusNonce: tab.focusNonce,
            providerSubagentId: nextProviderSubagent,
            parentAgentId: nextParent,
            threadKey: tab.threadKey,
            hostId: tab.hostId,
            cwd: tab.cwd,
            parentHostId: tab.parentHostId
        )
    }

    private mutating func evictIfNeeded(protecting protected: OrbitSessionScopeKey) {
        guard scopes.count > Self.maxScopes else { return }
        let sorted = scopes
            .filter { $0.key != protected }
            .sorted { lhs, rhs in
                if lhs.value.lastAccessedMs != rhs.value.lastAccessedMs {
                    return lhs.value.lastAccessedMs < rhs.value.lastAccessedMs
                }
                return lhs.key.storageKey < rhs.key.storageKey
            }
        let overflow = scopes.count - Self.maxScopes
        for entry in sorted.prefix(overflow) {
            scopes.removeValue(forKey: entry.key)
            closedTabsByScope.removeValue(forKey: entry.key)
        }
    }
}
