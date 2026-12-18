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
        selectedHostId = hostId
        selectedAgentId = agentId
        if let cwd {
            activeCwd = cwd
        }
    }

    /// Directly applies a fleet overview snapshot (useful for facade bridging and unit tests).
    public func applyOverview(_ next: FfiFleetOverview) {
        overview = next
        hosts = next.hosts
        totalPendingApprovals = next.totalPendingApprovals
        lastFleetRevision = max(lastFleetRevision, next.revision)

        // Prune removed hosts from cached details so deleted hosts never linger in memory.
        let liveIds = Set(next.hosts.map(\.hostId))
        hostDetailsById = hostDetailsById.filter { liveIds.contains($0.key) }
    }

    public func applySidebar(_ next: FfiFleetSidebar) {
        sidebar = next
        lastSidebarRevision = max(lastSidebarRevision, next.revision)
    }

    public func applyHostDetail(_ detail: FfiHostDetail, forHostId hostId: String) {
        hostDetailsById[hostId] = detail
    }

    /// Pulls `fleetOverview()` off the main thread with stale-response suppression.
    public func refreshOverview(
        core: OrbitMobileCore,
        executor: OrbitCoreExecutor = .shared,
        lane: OrbitCoreLane = .userInitiated
    ) async {
        overviewGeneration &+= 1
        let gen = overviewGeneration
        isRefreshingFleet = true
        defer {
            if overviewGeneration == gen {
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
        core: OrbitMobileCore,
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
        core: OrbitMobileCore,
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
            hostDetailsById[hostId] = fetched
        } else {
            hostDetailsById.removeValue(forKey: hostId)
        }
    }

    /// Reacts to a coalesced `OrbitCoreInvalidationBatch` from `OrbitCoreEventBridge`.
    public func applyInvalidation(
        _ batch: OrbitCoreInvalidationBatch,
        core: OrbitMobileCore,
        executor: OrbitCoreExecutor = .shared
    ) async {
        if batch.fleetRevision != nil {
            await refreshOverview(core: core, executor: executor)
            await refreshSidebar(core: core, executor: executor)
        } else if !batch.hosts.isEmpty {
            await refreshSidebar(core: core, executor: executor)
        }

        for hostId in batch.hosts.keys {
            if hostId == selectedHostId || hostDetailsById[hostId] != nil {
                await refreshHostDetail(hostId: hostId, core: core, executor: executor)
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
        isRefreshingFleet = false
        selectedHostId = nil
        selectedAgentId = nil
        activeCwd = nil
    }
}
