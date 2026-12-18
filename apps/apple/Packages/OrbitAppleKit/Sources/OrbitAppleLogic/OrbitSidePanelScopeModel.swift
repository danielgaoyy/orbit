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
        threadKey: String? = nil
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
            threadKey: threadKey
        )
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

    public init(
        isOpen: Bool = false,
        tabs: [OrbitSidePanelTab] = [],
        activeTabId: String? = nil,
        splitSecondaryTabId: String? = nil,
        width: Double = OrbitSidePanelScopeModel.defaultWidth,
        lastAccessedMs: Int64 = 0,
        userDismissed: Bool = false,
        unseenTabIDs: Set<String> = [],
        splitRatio: Double = OrbitSidePanelScopeModel.defaultSplitRatio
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
        self.init(
            isOpen: isOpen,
            tabs: tabs,
            activeTabId: activeTabId,
            splitSecondaryTabId: splitSecondaryTabId,
            width: width,
            lastAccessedMs: lastAccessedMs,
            userDismissed: userDismissed,
            unseenTabIDs: unseenTabIDs,
            splitRatio: splitRatio
        )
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
    public static let maxWidth: Double = 880
    public static let defaultWidth: Double = 460
    public static let minSplitRatio: Double = 0.25
    public static let maxSplitRatio: Double = 0.75
    public static let defaultSplitRatio: Double = 0.5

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
        } else {
            state.tabs.append(tab)
        }

        switch source {
        case .user:
            state.activeTabId = tab.id
            state.isOpen = true
            state.userDismissed = false
            state.unseenTabIDs.removeAll()
        case .auto:
            if state.isOpen {
                if state.activeTabId == nil && activate {
                    state.activeTabId = tab.id
                    state.unseenTabIDs.remove(tab.id)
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
                state.activeTabId = tab.id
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
                state.userDismissed = true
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
        let destination = insertAfter ? (targetIndex + 1) : targetIndex
        state.tabs.insert(moved, at: min(max(0, destination), state.tabs.count))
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
        in scope: OrbitSessionScopeKey,
        nowMs: Int64
    ) {
        guard scope.isValid else { return }
        var state = scopes[scope] ?? OrbitSessionSidePanelState(lastAccessedMs: nowMs)
        state.width = Self.clampWidth(width, viewportWidth: viewportWidth)
        if state.splitSecondaryTabId == state.activeTabId {
            state.splitSecondaryTabId = nil
        }

        state.lastAccessedMs = nowMs
        scopes[scope] = state
        evictIfNeeded(protecting: scope)
    }

    /// Promotes a draft composer's side-panel state (`hostId::__draft__`) directly onto a newly
    /// created session (`hostId::toAgentId`) and removes the temporary draft scope.
    public mutating func promoteDraftScope(
        hostId: String,
        toAgentId: String,
        nowMs: Int64
    ) {
        let draftScope = OrbitSessionScopeKey.draft(hostId: hostId)
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: toAgentId)
        guard draftScope.isValid, targetScope.isValid, draftScope != targetScope else { return }

        if var draftState = scopes.removeValue(forKey: draftScope) {
            draftState.tabs = draftState.tabs.map { tab in
                var updated = tab
                if updated.parentAgentId == OrbitSessionScopeKey.draftAgentId {
                    updated.parentAgentId = targetScope.agentId
                }
                return updated
            }
            draftState.lastAccessedMs = nowMs
            scopes[targetScope] = draftState
        }
        if let draftClosed = closedTabsByScope.removeValue(forKey: draftScope) {
            closedTabsByScope[targetScope] = draftClosed.map { tab in
                var updated = tab
                if updated.parentAgentId == OrbitSessionScopeKey.draftAgentId {
                    updated.parentAgentId = targetScope.agentId
                }
                return updated
            }
        }
        evictIfNeeded(protecting: targetScope)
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
            if scope.hostId == cleanHost {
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
            state.unseenTabIDs.subtract(removedIds)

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
            threadKey: tab.threadKey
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
