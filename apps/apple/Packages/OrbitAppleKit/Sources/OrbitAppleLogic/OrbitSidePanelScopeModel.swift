import Foundation

// MARK: - Shared Per-Session Right Side Panel / Inspector State Machine (`docs/design/side-panel.md`)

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
    public internal(set) var scopes: [OrbitSessionScopeKey: OrbitSessionSidePanelState]
    internal var closedTabsByScope: [OrbitSessionScopeKey: [OrbitSidePanelTab]]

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

    public mutating func closeTab(
        id tabId: String,
        in scope: OrbitSessionScopeKey,
        nowMs: Int64,
        keepOpenWhenEmpty: Bool = false
    ) {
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
                if !keepOpenWhenEmpty {
                    state.isOpen = false
                    state.userDismissed = true
                }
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
        let insertIdx = state.tabs.firstIndex(where: { !$0.isPinned }) ?? state.tabs.count
        state.tabs.insert(tab, at: insertIdx)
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
}
