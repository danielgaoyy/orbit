import Foundation

// MARK: - Scope Lifecycle: Draft Promotion, Optimistic Remapping, Pruning & LRU Eviction

extension OrbitSidePanelScopeModel {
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

    @discardableResult
    internal mutating func evictIfNeeded(protecting protected: OrbitSessionScopeKey) -> [OrbitSessionScopeKey] {
        guard scopes.count > Self.maxScopes else { return [] }
        let sorted = scopes
            .filter { $0.key != protected }
            .sorted { lhs, rhs in
                if lhs.value.lastAccessedMs != rhs.value.lastAccessedMs {
                    return lhs.value.lastAccessedMs < rhs.value.lastAccessedMs
                }
                return lhs.key.storageKey < rhs.key.storageKey
            }
        let overflow = scopes.count - Self.maxScopes
        var evicted: [OrbitSessionScopeKey] = []
        evicted.reserveCapacity(overflow)
        for entry in sorted.prefix(overflow) {
            scopes.removeValue(forKey: entry.key)
            closedTabsByScope.removeValue(forKey: entry.key)
            evicted.append(entry.key)
        }
        return evicted
    }
}
