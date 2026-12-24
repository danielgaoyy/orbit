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
    /// Isolated `@Observable` panel width so 120Hz sash drags update width observers only,
    /// without mutating `model` or invalidating `tabs`/`activeTab`/`unseenTabIDs` observers.
    public private(set) var panelWidth: Double
    /// Scalar mirror of `isOpen` for the active scope so AppKit split-view observers can track
    /// open/collapse state without re-firing on unrelated tab switches or width drags.
    public private(set) var isActiveScopeOpen: Bool = false
    /// Monotonic counter incremented strictly on session scope switches so AppKit split views can
    /// snap open/closed with zero transition flash (`docs/design/side-panel.md` §5).
    public private(set) var scopeSwitchNonce: UInt64 = 0
    /// `true` when the latest `isActiveScopeOpen` transition resulted from switching scopes rather
    /// than an explicit user toggle or tab open/close inside the current scope.
    public private(set) var lastOpenTransitionWasScopeSwitch: Bool = false

    @ObservationIgnored
    private let defaults: UserDefaults?
    @ObservationIgnored
    private let persistenceKey: String
    @ObservationIgnored
    private let clockMs: () -> Int64
    @ObservationIgnored
    private var debouncedPersistTask: Task<Void, Never>?
    @ObservationIgnored
    private var pendingWidthSyncScope: OrbitSessionScopeKey?
    /// Invoked whenever LRU capacity eviction drops one or more side-panel scopes so hosts can
    /// tear down associated `WKWebView` surfaces and transient workbench state.
    @ObservationIgnored
    public var onScopesEvicted: (([OrbitSessionScopeKey]) -> Void)?

    public init(
        defaults: UserDefaults? = .standard,
        persistenceKey: String = OrbitSidePanelScopeStore.defaultPersistenceKey,
        clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.defaults = defaults
        self.persistenceKey = persistenceKey
        self.clockMs = clockMs
        let initialModel: OrbitSidePanelScopeModel
        if let defaults,
           let data = defaults.data(forKey: persistenceKey),
           let decoded = try? JSONDecoder().decode(OrbitSidePanelScopeModel.self, from: data) {
            initialModel = decoded
        } else {
            initialModel = OrbitSidePanelScopeModel()
        }
        self.model = initialModel
        self.panelWidth = initialModel.panelWidth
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
                scopeSwitchNonce &+= 1
                syncActiveOpenFlag(fromScopeSwitch: true)
            }
            return
        }
        let next = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        guard next.isValid else {
            if activeScope != nil {
                activeScope = nil
                scopeSwitchNonce &+= 1
                syncActiveOpenFlag(fromScopeSwitch: true)
            }
            return
        }
        guard activeScope != next else { return }
        activeScope = next
        scopeSwitchNonce &+= 1
        // Only touch `model` when `next` actually has persisted side-panel state so switching
        // between conversations without side-panel tabs triggers zero `@Observable model` fan-out.
        if model.scopes[next] != nil {
            mutateModelTrackingEvictions { $0.touch(next, nowMs: clockMs()) }
        }
        syncActiveOpenFlag(fromScopeSwitch: true)
    }

    public func openTab(
        _ tab: OrbitSidePanelTab,
        in scope: OrbitSessionScopeKey? = nil,
        source: OrbitSidePanelOpenSource = .user,
        activate: Bool = true
    ) {
        guard let target = resolvedScope(scope) else { return }
        mutateModelTrackingEvictions {
            $0.openTab(tab, in: target, nowMs: clockMs(), source: source, activate: activate)
        }
        syncActiveOpenFlag(fromScopeSwitch: false)
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func selectTab(id tabId: String, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.selectTab(id: tabId, in: target, nowMs: clockMs())
        syncActiveOpenFlag(fromScopeSwitch: false)
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func closeTab(
        id tabId: String,
        in scope: OrbitSessionScopeKey? = nil,
        keepOpenWhenEmpty: Bool = false
    ) {
        guard let target = resolvedScope(scope) else { return }
        model.closeTab(id: tabId, in: target, nowMs: clockMs(), keepOpenWhenEmpty: keepOpenWhenEmpty)
        syncActiveOpenFlag(fromScopeSwitch: false)
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func togglePinTab(id tabId: String, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.togglePinTab(id: tabId, in: target, nowMs: clockMs())
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func setTabPinned(_ pinned: Bool, id tabId: String, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.setTabPinned(pinned, id: tabId, in: target, nowMs: clockMs())
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func closeOtherTabs(keepingId tabId: String, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.closeOtherTabs(keepingId: tabId, in: target, nowMs: clockMs())
        syncActiveOpenFlag(fromScopeSwitch: false)
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func closeTabsToRight(ofId tabId: String, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.closeTabsToRight(ofId: tabId, in: target, nowMs: clockMs())
        syncActiveOpenFlag(fromScopeSwitch: false)
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func closeAllUnpinnedTabs(in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.closeAllUnpinnedTabs(in: target, nowMs: clockMs())
        syncActiveOpenFlag(fromScopeSwitch: false)
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    @discardableResult
    public func stepActiveTab(delta: Int, in scope: OrbitSessionScopeKey? = nil) -> OrbitSidePanelTab? {
        guard let target = resolvedScope(scope) else { return nil }
        let next = model.stepActiveTab(delta: delta, in: target, nowMs: clockMs())
        if next != nil {
            syncActiveOpenFlag(fromScopeSwitch: false)
            scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
        }
        return next
    }

    @discardableResult
    public func reopenLastClosedTab(
        in scope: OrbitSessionScopeKey? = nil,
        isTargetAlive: ((OrbitSidePanelTab) -> Bool)? = nil
    ) -> OrbitSidePanelTab? {
        guard let target = resolvedScope(scope) else { return nil }
        let restored = model.reopenLastClosedTab(in: target, nowMs: clockMs(), isTargetAlive: isTargetAlive)
        syncActiveOpenFlag(fromScopeSwitch: false)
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
        let clamped = OrbitSidePanelScopeModel.clampWidth(width, viewportWidth: viewportWidth)
        if panelWidth != clamped {
            panelWidth = clamped
        }
        pendingWidthSyncScope = resolvedScope(scope)
        if persistImmediately {
            persist()
        } else {
            scheduleDebouncedPersist(delayNs: Self.widthPersistDebounceNs)
        }
    }

    /// Promotes a draft scope (`hostId::__draft__`) onto a newly created session (`hostId::toAgentId`)
    /// and retargets `activeScope` seamlessly if the user is currently viewing the draft scope.
    public func promoteDraftScope(hostId: String, toAgentId: String, newCwd: String? = nil) {
        let draftScope = draftScopeKey(hostId: hostId)
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: toAgentId)
        guard draftScope.isValid, targetScope.isValid, draftScope != targetScope else { return }
        mutateModelTrackingEvictions {
            $0.promoteDraftScope(hostId: hostId, toAgentId: toAgentId, nowMs: clockMs(), newCwd: newCwd)
        }
        if activeScope == draftScope {
            activeScope = targetScope
            scopeSwitchNonce &+= 1
        }
        syncActiveOpenFlag(fromScopeSwitch: true)
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    /// Remaps an optimistic session key (`opt_*`) to its authoritative daemon agent ID across
    /// active/cached scopes and subagent/peer tabs.
    public func remapOptimisticScope(hostId: String, oldAgentId: String, newAgentId: String) {
        let oldScope = OrbitSessionScopeKey(hostId: hostId, agentId: oldAgentId)
        let newScope = OrbitSessionScopeKey(hostId: hostId, agentId: newAgentId)
        guard oldScope.isValid, newScope.isValid, oldScope != newScope else { return }
        mutateModelTrackingEvictions {
            $0.remapOptimisticScope(hostId: hostId, oldAgentId: oldAgentId, newAgentId: newAgentId, nowMs: clockMs())
        }
        if activeScope == oldScope {
            activeScope = newScope
            scopeSwitchNonce &+= 1
        }
        syncActiveOpenFlag(fromScopeSwitch: true)
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    public func removeScope(_ scope: OrbitSessionScopeKey) {
        model.removeScope(scope)
        if activeScope == scope {
            activeScope = nil
            scopeSwitchNonce &+= 1
        }
        syncActiveOpenFlag(fromScopeSwitch: true)
        scheduleDebouncedPersist(delayNs: Self.statePersistDebounceNs)
    }

    /// Drops an archived or deleted scope and prunes any referencing subagent/peer tabs across
    /// all cached scopes.
    public func dropScope(_ scope: OrbitSessionScopeKey) {
        model.dropScope(scope, nowMs: clockMs())
        if activeScope == scope {
            activeScope = nil
            scopeSwitchNonce &+= 1
        } else if isActiveScopeOpen != activeState.isOpen {
            scopeSwitchNonce &+= 1
        }
        syncActiveOpenFlag(fromScopeSwitch: true)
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
        pendingWidthSyncScope = nil
        let fresh = OrbitSidePanelScopeModel()
        model = fresh
        if panelWidth != fresh.panelWidth {
            panelWidth = fresh.panelWidth
        }
        activeScope = nil
        scopeSwitchNonce &+= 1
        syncActiveOpenFlag(fromScopeSwitch: true)
        defaults?.removeObject(forKey: persistenceKey)
    }

    public func persist() {
        debouncedPersistTask?.cancel()
        debouncedPersistTask = nil
        guard let defaults else { return }
        let snapshot = makePersistableSnapshot()
        if let encoded = try? JSONEncoder().encode(snapshot) {
            defaults.set(encoded, forKey: persistenceKey)
        }
    }

    private func makePersistableSnapshot() -> OrbitSidePanelScopeModel {
        var copy = model
        if copy.panelWidth != panelWidth || pendingWidthSyncScope != nil {
            copy.setWidth(panelWidth, in: pendingWidthSyncScope, nowMs: clockMs())
        }
        return copy.sanitizedForPersistence()
    }

    private func syncActiveOpenFlag(fromScopeSwitch: Bool = false) {
        let next = activeState.isOpen
        if isActiveScopeOpen != next {
            lastOpenTransitionWasScopeSwitch = fromScopeSwitch
            isActiveScopeOpen = next
        } else if !fromScopeSwitch {
            lastOpenTransitionWasScopeSwitch = false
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
            guard !Task.isCancelled, let snapshot = self?.makePersistableSnapshot() else { return }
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

    /// Runs a model mutation that may insert a new scope and trigger LRU eviction, notifying
    /// `onScopesEvicted` in O(1) fast-path when below `maxScopes`.
    private func mutateModelTrackingEvictions(_ body: (inout OrbitSidePanelScopeModel) -> Void) {
        let atCapacity = onScopesEvicted != nil && model.scopes.count >= OrbitSidePanelScopeModel.maxScopes
        let beforeKeys: Set<OrbitSessionScopeKey>? = atCapacity ? Set(model.scopes.keys) : nil
        body(&model)
        if let beforeKeys, let callback = onScopesEvicted {
            let evicted = beforeKeys.filter { model.scopes[$0] == nil }
            if !evicted.isEmpty {
                callback(Array(evicted))
            }
        }
    }
}
