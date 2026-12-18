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

/// Stable scoped key identifying a single conversation's inspector state across the multi-host fleet.
public struct OrbitSessionScopeKey: Codable, Equatable, Hashable, Sendable {
    public let hostId: String
    public let agentId: String

    public init(hostId: String, agentId: String) {
        self.hostId = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.agentId = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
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

    public init(
        id: String,
        kind: OrbitSidePanelTabKind,
        title: String,
        targetId: String? = nil,
        isPinned: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.targetId = targetId
        self.isPinned = isPinned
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

    public init(
        isOpen: Bool = false,
        tabs: [OrbitSidePanelTab] = [],
        activeTabId: String? = nil,
        splitSecondaryTabId: String? = nil,
        width: Double = OrbitSidePanelScopeModel.defaultWidth,
        lastAccessedMs: Int64 = 0
    ) {
        self.isOpen = isOpen
        self.tabs = tabs
        self.activeTabId = activeTabId
        self.splitSecondaryTabId = splitSecondaryTabId
        self.width = OrbitSidePanelScopeModel.clampWidth(width)
        self.lastAccessedMs = lastAccessedMs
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

/// Pure, bounded LRU (`maxScopes = 100`) state machine enforcing `docs/design/side-panel.md`:
/// - Zero state bleed across `(hostId, agentId)` sessions
/// - Width clamping (`minWidth`..`maxWidth`, optionally clamped against viewport width)
/// - Deterministic recently-closed tab restoration (`⌘⇧T`) per session
/// - LRU eviction preserving active scope
public struct OrbitSidePanelScopeModel: Codable, Equatable, Sendable {
    public static let maxScopes: Int = 100
    public static let maxClosedHistoryPerScope: Int = 20
    public static let minWidth: Double = 320
    public static let maxWidth: Double = 880
    public static let defaultWidth: Double = 460

    public private(set) var scopes: [OrbitSessionScopeKey: OrbitSessionSidePanelState]
    private var closedTabsByScope: [OrbitSessionScopeKey: [OrbitSidePanelTab]]

    public init(
        scopes: [OrbitSessionScopeKey: OrbitSessionSidePanelState] = [:],
        closedTabsByScope: [OrbitSessionScopeKey: [OrbitSidePanelTab]] = [:]
    ) {
        self.scopes = scopes
        self.closedTabsByScope = closedTabsByScope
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
    public mutating func openTab(
        _ tab: OrbitSidePanelTab,
        in scope: OrbitSessionScopeKey,
        nowMs: Int64
    ) {
        guard scope.isValid else { return }
        var state = scopes[scope] ?? OrbitSessionSidePanelState(lastAccessedMs: nowMs)
        if let idx = state.tabs.firstIndex(where: { $0.id == tab.id }) {
            state.tabs[idx].title = tab.title
            state.tabs[idx].targetId = tab.targetId
        } else {
            state.tabs.append(tab)
        }
        state.activeTabId = tab.id
        state.isOpen = true
        state.lastAccessedMs = nowMs
        scopes[scope] = state
        evictIfNeeded(protecting: scope)
    }

    public mutating func setOpen(_ isOpen: Bool, in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid else { return }
        var state = scopes[scope] ?? OrbitSessionSidePanelState(lastAccessedMs: nowMs)
        state.isOpen = isOpen
        state.lastAccessedMs = nowMs
        scopes[scope] = state
        evictIfNeeded(protecting: scope)
    }

    public mutating func toggleOpen(in scope: OrbitSessionScopeKey, nowMs: Int64) {
        let currentlyOpen = state(for: scope).isOpen
        setOpen(!currentlyOpen, in: scope, nowMs: nowMs)
    }

    public mutating func selectTab(id tabId: String, in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid, var state = scopes[scope] else { return }
        guard state.tabs.contains(where: { $0.id == tabId }) else { return }
        state.activeTabId = tabId
        state.isOpen = true
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    public mutating func closeTab(id tabId: String, in scope: OrbitSessionScopeKey, nowMs: Int64) {
        guard scope.isValid, var state = scopes[scope] else { return }
        guard let idx = state.tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let removed = state.tabs.remove(at: idx)
        var history = closedTabsByScope[scope] ?? []
        history.append(removed)
        if history.count > Self.maxClosedHistoryPerScope {
            history.removeFirst(history.count - Self.maxClosedHistoryPerScope)
        }
        closedTabsByScope[scope] = history

        if state.splitSecondaryTabId == tabId {
            state.splitSecondaryTabId = nil
        }
        if state.activeTabId == tabId {
            if state.tabs.isEmpty {
                state.activeTabId = nil
                state.isOpen = false
            } else {
                let nextIdx = min(idx, state.tabs.count - 1)
                state.activeTabId = state.tabs[nextIdx].id
            }
        }
        state.lastAccessedMs = nowMs
        scopes[scope] = state
    }

    /// Reopens the most recently closed tab in `scope` (`⌘⇧T`).
    @discardableResult
    public mutating func reopenLastClosedTab(in scope: OrbitSessionScopeKey, nowMs: Int64) -> OrbitSidePanelTab? {
        guard scope.isValid, var history = closedTabsByScope[scope], let restored = history.popLast() else {
            return nil
        }
        closedTabsByScope[scope] = history
        openTab(restored, in: scope, nowMs: nowMs)
        return restored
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

    public mutating func setWidth(
        _ width: Double,
        viewportWidth: Double? = nil,
        in scope: OrbitSessionScopeKey,
        nowMs: Int64
    ) {
        guard scope.isValid else { return }
        var state = scopes[scope] ?? OrbitSessionSidePanelState(lastAccessedMs: nowMs)
        state.width = Self.clampWidth(width, viewportWidth: viewportWidth)
        state.lastAccessedMs = nowMs
        scopes[scope] = state
        evictIfNeeded(protecting: scope)
    }

    public mutating func removeScope(_ scope: OrbitSessionScopeKey) {
        scopes.removeValue(forKey: scope)
        closedTabsByScope.removeValue(forKey: scope)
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
