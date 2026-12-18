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

    public private(set) var model: OrbitSidePanelScopeModel
    public private(set) var activeScope: OrbitSessionScopeKey?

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

    public func state(for scope: OrbitSessionScopeKey) -> OrbitSessionSidePanelState {
        model.state(for: scope)
    }

    /// Switches the active `(hostId, agentId)` scope deterministically with zero cross-session bleed.
    /// Avoids mutating `@Observable model` when `activeScope` is already set to `next`.
    public func setActiveScope(hostId: String?, agentId: String?) {
        guard let hostId, let agentId else {
            if activeScope != nil {
                activeScope = nil
            }
            return
        }
        let next = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        guard next.isValid else {
            if activeScope != nil {
                activeScope = nil
            }
            return
        }
        guard activeScope != next else { return }
        activeScope = next
        model.touch(next, nowMs: clockMs())
    }

    public func openTab(_ tab: OrbitSidePanelTab, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.openTab(tab, in: target, nowMs: clockMs())
        persist()
    }

    public func selectTab(id tabId: String, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.selectTab(id: tabId, in: target, nowMs: clockMs())
        persist()
    }

    public func closeTab(id tabId: String, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.closeTab(id: tabId, in: target, nowMs: clockMs())
        persist()
    }

    @discardableResult
    public func reopenLastClosedTab(in scope: OrbitSessionScopeKey? = nil) -> OrbitSidePanelTab? {
        guard let target = resolvedScope(scope) else { return nil }
        let restored = model.reopenLastClosedTab(in: target, nowMs: clockMs())
        if restored != nil {
            persist()
        }
        return restored
    }

    public func setOpen(_ isOpen: Bool, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.setOpen(isOpen, in: target, nowMs: clockMs())
        persist()
    }

    public func toggleOpen(in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.toggleOpen(in: target, nowMs: clockMs())
        persist()
    }

    public func setSplitSecondaryTab(id tabId: String?, in scope: OrbitSessionScopeKey? = nil) {
        guard let target = resolvedScope(scope) else { return }
        model.setSplitSecondaryTab(id: tabId, in: target, nowMs: clockMs())
        persist()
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
            scheduleDebouncedPersist()
        }
    }

    public func removeScope(_ scope: OrbitSessionScopeKey) {
        model.removeScope(scope)
        if activeScope == scope {
            activeScope = nil
        }
        persist()
    }

    public func resetAll() {
        debouncedPersistTask?.cancel()
        debouncedPersistTask = nil
        model = OrbitSidePanelScopeModel()
        activeScope = nil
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

    private func scheduleDebouncedPersist() {
        guard defaults != nil else { return }
        debouncedPersistTask?.cancel()
        debouncedPersistTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.widthPersistDebounceNs)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.persist()
        }
    }

    private func resolvedScope(_ explicit: OrbitSessionScopeKey?) -> OrbitSessionScopeKey? {
        let candidate = explicit ?? activeScope
        guard let candidate, candidate.isValid else { return nil }
        return candidate
    }
}
