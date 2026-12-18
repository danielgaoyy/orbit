import Foundation
import Observation

// MARK: - Observable Shared Side Panel Scope Store (iOS Duo / iPadOS / macOS)

/// `@MainActor @Observable` reactive wrapper around `OrbitSidePanelScopeModel` backed by
/// `UserDefaults` persistence. Shared across `apps/ios` (Duo Book / iPad Split) and `apps/macos`
/// (Right Workbench Side Panel) to guarantee zero state bleed across `(hostId, agentId)` scopes.
@MainActor
@Observable
public final class OrbitSidePanelScopeStore {
    nonisolated public static let defaultPersistenceKey = "orbit.apple.sidePanelScopes.v1"
    nonisolated public static let widthPersistDebounceNs: UInt64 = 250_000_000
    nonisolated public static let statePersistDebounceNs: UInt64 = 120_000_000

    public private(set) var model: OrbitSidePanelScopeModel
    public private(set) var activeScope: OrbitSessionScopeKey?
    /// Scalar mirror of `isOpen` for the active scope so AppKit split-view observers can track
    /// open/collapse state without re-firing on unrelated tab switches or width drags.
    public private(set) var isActiveScopeOpen: Bool = false

    @ObservationIgnored
    private let defaults: UserDefaults?
    @ObservationIgnored
    private let persistenceKey: String
    @ObservationIgnored
    private let clockMs: () -> Int64
    @ObservationIgnored
    private var debouncedPersistTask: Task<Void, Never>?

    public init(
        defaults: UserDefaults? = .standard,
        persistenceKey: String = OrbitSidePanelScopeStore.defaultPersistenceKey,
        clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.defaults = defaults
        self.persistenceKey = persistenceKey
        self.clockMs = clockMs
        if let defaults,
           let data = defaults.data(forKey: persistenceKey),
           let decoded = try? JSONDecoder().decode(OrbitSidePanelScopeModel.self, from: data) {
            self.model = decoded
        } else {
            self.model = OrbitSidePanelScopeModel()
        }
        self.isActiveScopeOpen = false
    }

    deinit {
        debouncedPersistTask?.cancel()
    }

    /// Snapshot of the currently active session's side panel state (or a clean closed default).
    public var activeState: OrbitSessionSidePanelState {
        guard let activeScope, activeScope.isValid else {
            return OrbitSessionSidePanelState()
        }
        return model.state(for: activeScope)
    }

    public var isOpen: Bool { activeState.isOpen }
    public var tabs: [OrbitSidePanelTab] { activeState.tabs }
    public var activeTab: OrbitSidePanelTab? { activeState.activeTab }
    public var splitSecondaryTab: OrbitSidePanelTab? { activeState.splitSecondaryTab }
    public var panelWidth: Double { activeState.width }
    public var userDismissed: Bool { activeState.userDismissed }
    public var unseenTabIDs: Set<String> { activeState.unseenTabIDs }
    public var splitRatio: Double { activeState.splitRatio }

    public static func draftScopeKey(hostId: String) -> OrbitSessionScopeKey {
        OrbitSessionScopeKey.draft(hostId: hostId)
    }

    public func draftScopeKey(hostId: String) -> OrbitSessionScopeKey {
        OrbitSessionScopeKey.draft(hostId: hostId)
    }

    public func state(for scope: OrbitSessionScopeKey) -> OrbitSessionSidePanelState {
        model.state(for: scope)
    }

    /// Switches the active `(hostId, agentId)` scope deterministically with zero cross-session bleed.
    /// Avoids mutating `@Observable model` when `activeScope` is already set to `next`.
    public func setActiveScope(hostId: String?, agentId: String?) {
        guard let hostId, let agentId else {
            if activeScope != nil {
                activeScope = nil
                syncActiveOpenFlag()
            }
            return
        }
        let next = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        guard next.isValid else {
            if activeScope != nil {
                activeScope = nil
                syncActiveOpenFlag()
            }
            return
        }
        guard activeScope != next else { return }
        activeScope = next
        model.touch(next, nowMs: clockMs())
        syncActiveOpenFlag()
    }

    public func openTab(
        _ tab: OrbitSidePanelTab,
        in scope: OrbitSessionScopeKey? = nil,
        source: OrbitSidePanelOpenSource = .user,
        activate: Bool = true
    ) {
        guard let target = resolvedScope(scope) else { return }
        model.openTab(tab, in: target, nowMs: clockMs(), source: source, activate: activate)
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func selectTab(id tabId: String, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.selectTab(id: tabId, in: target, nowMs: clockMs())
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func closeTab(id tabId: String, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.closeTab(id: tabId, in: target, nowMs: clockMs())
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    @discardableResult
    public func reopenLastClosedTab(
        in scope: OrbitSessionScopeKey? = nil,
        isTargetAlive: ((OrbitSidePanelTab) -> Bool)? = nil
    ) -> OrbitSidePanelTab? {
        guard let target = resolvedScope(scope) else { return nil }
        let restored = model.reopenLastClosedTab(in: target, nowMs: clockMs(), isTargetAlive: isTargetAlive)
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
        return restored
    }

    public func reorderTabs(
        sourceId: String,
        targetId: String,
        insertAfter: Bool,
        in scope: OrbitSessionScopeKey? = nil
    ) {
        guard let target = resolvedScope(scope) else { return }
        model.reorderTabs(sourceId: sourceId, targetId: targetId, insertAfter: insertAfter, in: target, nowMs: clockMs())
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func setOpen(_ isOpen: Bool, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.setOpen(isOpen, in: target, nowMs: clockMs())
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func toggleOpen(in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.toggleOpen(in: target, nowMs: clockMs())
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func markAllTabsSeen(in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        guard !model.state(for: target).unseenTabIDs.isEmpty else { return }
        model.markAllTabsSeen(in: target, nowMs: clockMs())
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func setSplitSecondaryTab(id tabId: String?, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.setSplitSecondaryTab(id: tabId, in: target, nowMs: clockMs())
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func setSplitRatio(
        _ ratio: Double,
        in scope: OrbitSessionScopeKey? = nil,
        persistImmediately: Bool = false
    ) {
        guard let target = resolvedScope(scope) else { return }
        model.setSplitRatio(ratio, in: target, nowMs: clockMs())
        if persistImmediately {
            persist()
        } else {
            scheduleDebouncedPersist(delayNs: Self.widthPersistDebounceNs)
        }
    }

    public func setWidth(
        _ width: Double,
        viewportWidth: Double? = nil,
        in scope: OrbitSessionScopeKey? = nil,
        persistImmediately: Bool = false
    ) {
        guard let target = resolvedScope(scope) else { return }
        model.setWidth(width, viewportWidth: viewportWidth, in: target, nowMs: clockMs())
        if persistImmediately {
            persist()
        } else {
            scheduleDebouncedPersist(delayNs: Self.widthPersistDebounceNs)
        }
    }

    /// Promotes a draft scope (`hostId::__draft__`) onto a newly created session (`hostId::toAgentId`)
    /// and retargets `activeScope` seamlessly if the user is currently viewing the draft scope.
    public func promoteDraftScope(hostId: String, toAgentId: String) {
        let draftScope = draftScopeKey(hostId: hostId)
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: toAgentId)
        guard draftScope.isValid, targetScope.isValid, draftScope != targetScope else { return }
        model.promoteDraftScope(hostId: hostId, toAgentId: toAgentId, nowMs: clockMs())
        if activeScope == draftScope {
            activeScope = targetScope
        }
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    /// Remaps an optimistic session key (`opt_*`) to its authoritative daemon agent ID across
    /// active/cached scopes and subagent/peer tabs.
    public func remapOptimisticScope(hostId: String, oldAgentId: String, newAgentId: String) {
        let oldScope = OrbitSessionScopeKey(hostId: hostId, agentId: oldAgentId)
        let newScope = OrbitSessionScopeKey(hostId: hostId, agentId: newAgentId)
        guard oldScope.isValid, newScope.isValid, oldScope != newScope else { return }
        model.remapOptimisticScope(hostId: hostId, oldAgentId: oldAgentId, newAgentId: newAgentId, nowMs: clockMs())
        if activeScope == oldScope {
            activeScope = newScope
        }
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func removeScope(_ scope: OrbitSessionScopeKey) {
        model.removeScope(scope)
        if activeScope == scope {
            activeScope = nil
        }
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    /// Drops an archived or deleted scope and prunes any referencing subagent/peer tabs across
    /// all cached scopes.
    public func dropScope(_ scope: OrbitSessionScopeKey) {
        model.dropScope(scope, nowMs: clockMs())
        if activeScope == scope {
            activeScope = nil
        }
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    /// Prunes subagent/peer tabs targeting `(hostId, agentId)` from all scopes and closed stacks.
    public func removeSubagentTabs(hostId: String, agentId: String) {
        model.removeSubagentTabs(hostId: hostId, agentId: agentId, nowMs: clockMs())
        syncActiveOpenFlag()
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func resetAll() {
        debouncedPersistTask?.cancel()
        debouncedPersistTask = nil
        model = OrbitSidePanelScopeModel()
        activeScope = nil
        syncActiveOpenFlag()
        defaults?.removeObject(forKey: persistenceKey)
    }

    public func persist() {
        debouncedPersistTask?.cancel()
        debouncedPersistTask = nil
        guard let defaults else { return }
        if let encoded = try? JSONEncoder().encode(model) {
            defaults.set(encoded, forKey: persistenceKey)
        }
    }

    private func syncActiveOpenFlag() {
        let next = activeState.isOpen
        if isActiveScopeOpen != next {
            isActiveScopeOpen = next
        }
    }

    private func scheduleDebouncedPersist(delayNs: UInt64 = OrbitSidePanelScopeStore.widthPersistDebounceNs) {
        guard defaults != nil else { return }
        let key = persistenceKey
        debouncedPersistTask?.cancel()
        debouncedPersistTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            guard !Task.isCancelled, let snapshot = self?.model else { return }
            let encoded: Data? = await Task.detached(priority: .utility) {
                try? JSONEncoder().encode(snapshot)
            }.value
            guard let self, !Task.isCancelled, let encoded else { return }
            self.defaults?.set(encoded, forKey: key)
        }
    }

    private func resolvedScope(_ explicit: OrbitSessionScopeKey?) -> OrbitSessionScopeKey? {
        let candidate = explicit ?? activeScope
        guard let candidate, candidate.isValid else { return nil }
        return candidate
    }
}
