import Foundation
import Observation
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Shared Multi-Host Fleet & Sidebar Domain Store (iOS Strangler Fig + macOS Phase 2)

/// `@MainActor @Observable` domain store owning the multi-host fleet overview, sidebar tree,
/// per-host detail snapshots, and active session routing.
///
/// All UniFFI pulls run off the main thread via `OrbitCoreExecutor` with monotonic generation
/// guards so stale out-of-order responses never overwrite newer state.
@MainActor
@Observable
public final class OrbitFleetStore {
    public private(set) var overview: FfiFleetOverview?
    public private(set) var hosts: [FfiHostCard] = []
    public private(set) var sidebar: FfiFleetSidebar?
    public private(set) var hostDetailsById: [String: FfiHostDetail] = [:]
    public private(set) var totalPendingApprovals: UInt32 = 0
    public private(set) var isRefreshingFleet: Bool = false
    public private(set) var lastFleetRevision: UInt64 = 0
    public private(set) var lastSidebarRevision: UInt64 = 0
    /// Monotonic snapshot counters bumped strictly when `sidebar` or `hosts` actually mutate
    /// (including same-revision search/filter refreshes and quiet read updates).
    public private(set) var sidebarSnapshotVersion: UInt64 = 0
    public private(set) var hostsVersion: UInt64 = 0

    public var selectedHostId: String?
    public var selectedAgentId: String?
    public var activeCwd: String?
    public var sort: FfiSidebarProjectSort = .recent
    public var filter: FfiSidebarThreadFilter = .all
    public var searchQuery: String = ""

    @ObservationIgnored
    private var overviewGeneration: UInt64 = 0
    @ObservationIgnored
    private var sidebarGeneration: UInt64 = 0
    @ObservationIgnored
    private var hostDetailGenerationByHost: [String: UInt64] = [:]

    public init() {}

    public var activeHost: FfiHostCard? {
        guard let selectedHostId else { return nil }
        return hosts.first(where: { $0.hostId == selectedHostId })
    }

    public var activeHostDetail: FfiHostDetail? {
        guard let selectedHostId else { return nil }
        return hostDetailsById[selectedHostId]
    }

    public var activeScope: OrbitSessionScopeKey? {
        guard let selectedHostId, let selectedAgentId else { return nil }
        let key = OrbitSessionScopeKey(hostId: selectedHostId, agentId: selectedAgentId)
        return key.isValid ? key : nil
    }

    public func detail(forHostId hostId: String) -> FfiHostDetail? {
        hostDetailsById[hostId]
    }

    public func selectSession(hostId: String?, agentId: String?, cwd: String? = nil) {
        if selectedHostId != hostId {
            selectedHostId = hostId
        }
        if selectedAgentId != agentId {
            selectedAgentId = agentId
        }
        if let cwd, activeCwd != cwd {
            activeCwd = cwd
        }
    }

    private static func overviewEqualsIgnoringRevision(_ lhs: FfiFleetOverview?, _ rhs: FfiFleetOverview) -> Bool {
        guard var old = lhs else { return false }
        old.revision = rhs.revision
        return old == rhs
    }

    private static func sidebarEqualsIgnoringRevision(_ lhs: FfiFleetSidebar?, _ rhs: FfiFleetSidebar) -> Bool {
        guard var old = lhs else { return false }
        old.revision = rhs.revision
        return old == rhs
    }

    private static func hostDetailEqualsIgnoringRevision(_ lhs: FfiHostDetail?, _ rhs: FfiHostDetail) -> Bool {
        guard var old = lhs else { return false }
        old.revision = rhs.revision
        return old == rhs
    }

    /// Directly applies a fleet overview snapshot (useful for facade bridging and unit tests).
    public func applyOverview(_ next: FfiFleetOverview) {
        if !Self.overviewEqualsIgnoringRevision(overview, next) {
            overview = next
        }
        if hosts != next.hosts {
            hosts = next.hosts
            hostsVersion &+= 1
        }
        if totalPendingApprovals != next.totalPendingApprovals {
            totalPendingApprovals = next.totalPendingApprovals
        }
        let nextRev = max(lastFleetRevision, next.revision)
        if lastFleetRevision != nextRev {
            lastFleetRevision = nextRev
        }

        // Prune removed hosts from cached details only when a stale key is actually present,
        // preventing unconditional `@Observable` invalidation of `hostDetailsById` on every tick.
        if !hostDetailsById.isEmpty {
            let liveIds = Set(next.hosts.map(\.hostId))
            if hostDetailsById.keys.contains(where: { !liveIds.contains($0) }) {
                hostDetailsById = hostDetailsById.filter { liveIds.contains($0.key) }
            }
        }
    }

    public func applySidebar(_ next: FfiFleetSidebar) {
        if !Self.sidebarEqualsIgnoringRevision(sidebar, next) {
            sidebar = next
            sidebarSnapshotVersion &+= 1
        }
        let nextRev = max(lastSidebarRevision, next.revision)
        if lastSidebarRevision != nextRev {
            lastSidebarRevision = nextRev
        }
    }

    public func applyHostDetail(_ detail: FfiHostDetail, forHostId hostId: String) {
        if !Self.hostDetailEqualsIgnoringRevision(hostDetailsById[hostId], detail) {
            hostDetailsById[hostId] = detail
        }
    }

    /// Pulls `fleetOverview()` off the main thread with stale-response suppression.
    public func refreshOverview(
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        lane: OrbitCoreLane = .userInitiated,
        silent: Bool = false
    ) async {
        overviewGeneration &+= 1
        let gen = overviewGeneration
        if !silent && !isRefreshingFleet {
            isRefreshingFleet = true
        }
        defer {
            if overviewGeneration == gen && isRefreshingFleet {
                isRefreshingFleet = false
            }
        }

        let fetched = await executor.run(lane: lane) {
            core.fleetOverview()
        }
        guard overviewGeneration == gen else { return }
        applyOverview(fetched)
    }

    /// Pulls `fleetSidebar(...)` off the main thread with stale-response suppression.
    public func refreshSidebar(
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        lane: OrbitCoreLane = .userInitiated
    ) async {
        sidebarGeneration &+= 1
        let gen = sidebarGeneration
        let capturedSort = sort
        let capturedFilter = filter
        let capturedQuery = searchQuery
        let capturedHostId = selectedHostId
        let capturedAgentId = selectedAgentId
        let capturedCwd = activeCwd

        let fetched = await executor.run(lane: lane) {
            core.fleetSidebar(
                sort: capturedSort,
                filter: capturedFilter,
                query: capturedQuery,
                activeHostId: capturedHostId,
                activeAgentId: capturedAgentId,
                activeCwd: capturedCwd
            )
        }
        guard sidebarGeneration == gen else { return }
        applySidebar(fetched)
    }

    /// Pulls `hostDetail(hostId:)` off the main thread with per-host stale-response suppression.
    public func refreshHostDetail(
        hostId: String,
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        lane: OrbitCoreLane = .userInitiated
    ) async {
        guard !hostId.isEmpty else { return }
        let nextGen = (hostDetailGenerationByHost[hostId] ?? 0) &+ 1
        hostDetailGenerationByHost[hostId] = nextGen

        let fetched = await executor.run(lane: lane) {
            core.hostDetail(hostId: hostId)
        }
        guard hostDetailGenerationByHost[hostId] == nextGen else { return }
        if let fetched {
            applyHostDetail(fetched, forHostId: hostId)
        } else if hostDetailsById[hostId] != nil {
            hostDetailsById.removeValue(forKey: hostId)
        }
    }

    /// Warms per-host detail snapshots (`discoveredProjects`, `archivedAgents`, `goalRuns`,
    /// `schedules`, `providerSubagents`, `quotas`) across every online host in the fleet.
    /// Uses `.userInitiated` for the currently selected host and `.utility` for non-selected hosts
    /// so background fleet warming never contends with foreground UX.
    public func refreshAllOnlineHostDetails(
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared
    ) async {
        var seen = Set<String>()
        var onlineHostIds: [String] = []
        for host in hosts {
            let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
            guard isOnline, !host.hostId.isEmpty, seen.insert(host.hostId).inserted else {
                continue
            }
            onlineHostIds.append(host.hostId)
        }
        guard !onlineHostIds.isEmpty else { return }

        let activeHostId = selectedHostId
        onlineHostIds.sort { lhs, rhs in
            lhs == activeHostId && rhs != activeHostId
        }

        await withTaskGroup(of: Void.self) { group in
            for hostId in onlineHostIds {
                guard !Task.isCancelled else { break }
                let lane: OrbitCoreLane = (hostId == activeHostId) ? .userInitiated : .utility
                group.addTask { @MainActor in
                    guard !Task.isCancelled else { return }
                    await self.refreshHostDetail(hostId: hostId, core: core, executor: executor, lane: lane)
                }
            }
        }
    }

    /// Reacts to a coalesced `OrbitCoreInvalidationBatch` from `OrbitCoreEventBridge`,
    /// running independent overview, sidebar, and per-host detail pulls concurrently.
    public func applyInvalidation(
        _ batch: OrbitCoreInvalidationBatch,
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared
    ) async {
        let shouldRefreshOverview = batch.fleetRevision != nil
        let shouldRefreshSidebar = shouldRefreshOverview || !batch.hosts.isEmpty
        let activeHostId = selectedHostId
        let hostIdsToRefresh = batch.hosts.keys.filter { !$0.isEmpty }

        let hostIdRefreshSet = Set(hostIdsToRefresh)
        await withTaskGroup(of: Void.self) { group in
            if shouldRefreshOverview {
                group.addTask { @MainActor in
                    await self.refreshOverview(core: core, executor: executor, silent: true)
                }
            }
            if shouldRefreshSidebar {
                group.addTask { @MainActor in
                    await self.refreshSidebar(core: core, executor: executor)
                }
            }
            for hostId in hostIdsToRefresh {
                let lane: OrbitCoreLane = (hostId == activeHostId) ? .userInitiated : .utility
                group.addTask { @MainActor in
                    await self.refreshHostDetail(hostId: hostId, core: core, executor: executor, lane: lane)
                }
            }
        }
        if shouldRefreshOverview {
            let missingOnlineHostIds = hosts.compactMap { host -> String? in
                let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                guard isOnline,
                      !host.hostId.isEmpty,
                      hostDetailsById[host.hostId] == nil,
                      !hostIdRefreshSet.contains(host.hostId) else {
                    return nil
                }
                return host.hostId
            }
            if !missingOnlineHostIds.isEmpty {
                await withTaskGroup(of: Void.self) { group in
                    for hostId in missingOnlineHostIds {
                        let lane: OrbitCoreLane = (hostId == activeHostId) ? .userInitiated : .utility
                        group.addTask { @MainActor in
                            await self.refreshHostDetail(hostId: hostId, core: core, executor: executor, lane: lane)
                        }
                    }
                }
            }
        }
    }

    public func reset() {
        overviewGeneration &+= 1
        sidebarGeneration &+= 1
        hostDetailGenerationByHost.removeAll()
        overview = nil
        hosts = []
        sidebar = nil
        hostDetailsById = [:]
        totalPendingApprovals = 0
        lastFleetRevision = 0
        lastSidebarRevision = 0
        sidebarSnapshotVersion &+= 1
        hostsVersion &+= 1
        isRefreshingFleet = false
        selectedHostId = nil
        selectedAgentId = nil
        activeCwd = nil
    }
}
