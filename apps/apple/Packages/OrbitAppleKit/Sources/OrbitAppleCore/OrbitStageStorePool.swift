import Foundation
import Observation
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Bounded LRU Pool of Per-Session Stage Stores

/// Bounded LRU pool of `OrbitStageStore` instances keyed by `(hostId, agentId)`.
/// Keeps active Main Stage + concurrent Subagent/Peer panes isolated while capping memory.
@MainActor
@Observable
public final class OrbitStageStorePool {
    nonisolated public static let defaultMaxActiveStores: Int = 12

    public let maxActiveStores: Int
    @ObservationIgnored
    public let defaultTurnLimit: UInt32?
    public private(set) var storesByScope: [OrbitSessionScopeKey: OrbitStageStore] = [:]
    public private(set) var pinnedScopes: Set<OrbitSessionScopeKey> = []

    @ObservationIgnored
    private var untrackedStoresByScope: [OrbitSessionScopeKey: OrbitStageStore] = [:]
    @ObservationIgnored
    private var pinOwnersByScope: [OrbitSessionScopeKey: Set<String>] = [:]
    @ObservationIgnored
    private let clockMs: () -> Int64

    public init(
        maxActiveStores: Int = OrbitStageStorePool.defaultMaxActiveStores,
        defaultTurnLimit: UInt32? = nil,
        clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.maxActiveStores = max(2, maxActiveStores)
        self.defaultTurnLimit = defaultTurnLimit
        self.clockMs = clockMs
    }

    public func existingStore(for scope: OrbitSessionScopeKey) -> OrbitStageStore? {
        guard scope.isValid else { return nil }
        return storesByScope[scope]
    }

    /// Non-reactive lookup for views that already observe a specific `OrbitStageStore` directly,
    /// avoiding coarse invalidations whenever unrelated sessions enter or leave the pool.
    public func existingStoreUntracked(for scope: OrbitSessionScopeKey) -> OrbitStageStore? {
        guard scope.isValid else { return nil }
        return untrackedStoresByScope[scope]
    }

    @discardableResult
    public func store(for scope: OrbitSessionScopeKey) -> OrbitStageStore {
        let now = clockMs()
        guard scope.isValid else {
            return OrbitStageStore(scope: scope, nowMs: now, defaultTurnLimit: defaultTurnLimit)
        }
        if let existing = untrackedStoresByScope[scope] {
            existing.lastAccessedMs = now
            return existing
        }
        let created = OrbitStageStore(scope: scope, nowMs: now, defaultTurnLimit: defaultTurnLimit)
        untrackedStoresByScope[scope] = created
        storesByScope[scope] = created
        evictIfNeeded(protecting: scope)
        return created
    }

    public func isPinned(_ scope: OrbitSessionScopeKey) -> Bool {
        pinnedScopes.contains(scope)
    }

    /// Marks a scope as visibly mounted by `owner` (idempotent per `(scope, owner)` so repeated
    /// calls from the same surface never over-increment, while concurrent panes/windows sharing a
    /// session stay safely pinned until every owner unpins).
    public func pin(_ scope: OrbitSessionScopeKey, owner: String = "main") {
        guard scope.isValid else { return }
        var owners = pinOwnersByScope[scope] ?? []
        owners.insert(owner)
        pinOwnersByScope[scope] = owners
        if !pinnedScopes.contains(scope) {
            pinnedScopes.insert(scope)
        }
        untrackedStoresByScope[scope]?.lastAccessedMs = clockMs()
    }

    public func unpin(_ scope: OrbitSessionScopeKey, owner: String = "main") {
        guard var owners = pinOwnersByScope[scope] else {
            if pinnedScopes.remove(scope) != nil {
                evictIfNeeded(protecting: nil)
            }
            return
        }
        owners.remove(owner)
        if !owners.isEmpty {
            pinOwnersByScope[scope] = owners
            return
        }
        pinOwnersByScope.removeValue(forKey: scope)
        if pinnedScopes.remove(scope) != nil {
            evictIfNeeded(protecting: nil)
        }
    }

    public func evict(_ scope: OrbitSessionScopeKey) {
        pinOwnersByScope.removeValue(forKey: scope)
        pinnedScopes.remove(scope)
        untrackedStoresByScope.removeValue(forKey: scope)?.invalidateScopeGeneration()
        storesByScope.removeValue(forKey: scope)
    }

    public func resetAll() {
        for store in untrackedStoresByScope.values {
            store.invalidateScopeGeneration()
        }
        pinOwnersByScope.removeAll()
        pinnedScopes.removeAll()
        untrackedStoresByScope.removeAll()
        storesByScope.removeAll()
    }

    /// Trims unpinned cached stage stores under OS memory warnings.
    public func trimForMemoryPressure(keeping extraProtected: Set<OrbitSessionScopeKey> = []) {
        trimToRecent(maxUnpinned: 0, keeping: extraProtected)
    }

    /// Trims unpinned cached stage stores down to the `maxUnpinned` most recently accessed entries
    /// (used for idle/background soft memory reclamation while keeping instant switching for recent tabs).
    public func trimToRecent(
        maxUnpinned: Int,
        keeping extraProtected: Set<OrbitSessionScopeKey> = []
    ) {
        let protected = pinnedScopes.union(extraProtected)
        let keepCount = max(0, maxUnpinned)
        let unpinned = untrackedStoresByScope
            .filter { !protected.contains($0.key) }
            .sorted { lhs, rhs in
                if lhs.value.lastAccessedMs != rhs.value.lastAccessedMs {
                    return lhs.value.lastAccessedMs > rhs.value.lastAccessedMs
                }
                return lhs.key.storageKey < rhs.key.storageKey
            }
        guard unpinned.count > keepCount else { return }
        for entry in unpinned.dropFirst(keepCount) {
            untrackedStoresByScope.removeValue(forKey: entry.key)?.invalidateScopeGeneration()
        }
        storesByScope = untrackedStoresByScope
    }

    /// Pulls incremental deltas strictly for visibly mounted (`pinnedScopes`) stores invalidated
    /// by a coalesced `OrbitCoreInvalidationBatch` (prioritizing `primaryScope` and running
    /// concurrently), while marking unpinned warm stores `needsRefresh = true` for lazy refresh.
    public func applyInvalidation(
        _ batch: OrbitCoreInvalidationBatch,
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        primaryScope: OrbitSessionScopeKey? = nil
    ) async {
        var pinnedTargets: [OrbitStageStore] = []
        for timelineKey in batch.timelines.keys {
            let scope = OrbitSessionScopeKey(hostId: timelineKey.hostId, agentId: timelineKey.agentId)
            guard let targetStore = untrackedStoresByScope[scope] else { continue }
            if pinnedScopes.contains(scope) || scope == primaryScope {
                pinnedTargets.append(targetStore)
            } else {
                targetStore.needsRefresh = true
            }
        }
        guard !pinnedTargets.isEmpty else { return }
        if pinnedTargets.count == 1 {
            await pinnedTargets[0].refreshDelta(core: core, executor: executor)
            return
        }
        // Pull primary visible stage first, alongside any pinned aux panes concurrently.
        pinnedTargets.sort { lhs, rhs in
            lhs.scope == primaryScope && rhs.scope != primaryScope
        }
        await withTaskGroup(of: Void.self) { group in
            for targetStore in pinnedTargets {
                let lane: OrbitCoreLane = (targetStore.scope == primaryScope) ? .userInteractive : .userInitiated
                group.addTask { @MainActor in
                    await targetStore.refreshDelta(core: core, executor: executor, lane: lane)
                }
            }
        }
    }

    private func evictIfNeeded(protecting justCreated: OrbitSessionScopeKey?) {
        guard untrackedStoresByScope.count > maxActiveStores else { return }
        let candidates = untrackedStoresByScope
            .filter { key, _ in
                key != justCreated && !pinnedScopes.contains(key)
            }
            .sorted { lhs, rhs in
                if lhs.value.lastAccessedMs != rhs.value.lastAccessedMs {
                    return lhs.value.lastAccessedMs < rhs.value.lastAccessedMs
                }
                return lhs.key.storageKey < rhs.key.storageKey
            }
        let overflow = untrackedStoresByScope.count - maxActiveStores
        for entry in candidates.prefix(overflow) {
            untrackedStoresByScope.removeValue(forKey: entry.key)?.invalidateScopeGeneration()
            storesByScope.removeValue(forKey: entry.key)
        }
    }
}
