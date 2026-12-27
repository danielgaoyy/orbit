import Foundation
import Observation
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Shared Multi-Host Fleet & Sidebar Domain Store (iOS Strangler Fig + macOS Phase 2)

/// Latest non-observable streaming activity watermark (`latestSeq` + `updatedAtRfc3339`) for a
/// `(hostId, agentId)` session, kept up to date even when structural sidebar/host-detail equality
/// suppresses `@Observable` view invalidations during 30Hz token streaming.
public struct OrbitAgentActivityWatermark: Equatable, Hashable, Sendable {
    public let latestSeq: UInt64
    public let updatedAtRfc3339: String

    public init(latestSeq: UInt64, updatedAtRfc3339: String) {
        self.latestSeq = latestSeq
        self.updatedAtRfc3339 = updatedAtRfc3339
    }
}

/// Immutable O(1) cache token identifying a specific `OrbitFleetStore` instance and its current
/// `hostDetailsById` + `hosts` versions for downstream memoized projections (e.g. subagent lineage).
public struct OrbitFleetSnapshotToken: Equatable, Hashable, Sendable {
    public let instanceId: UInt64
    public let hostDetailsVersion: UInt64
    public let hostsVersion: UInt64

    public init(instanceId: UInt64, hostDetailsVersion: UInt64, hostsVersion: UInt64) {
        self.instanceId = instanceId
        self.hostDetailsVersion = hostDetailsVersion
        self.hostsVersion = hostsVersion
    }
}

/// `@MainActor @Observable` domain store owning the multi-host fleet overview, sidebar tree,
/// per-host detail snapshots, and active session routing.
///
/// All UniFFI pulls run off the main thread via `OrbitCoreExecutor` with monotonic generation
/// guards so stale out-of-order responses never overwrite newer state.
@MainActor
@Observable
public final class OrbitFleetStore {
    public private(set) var overview: FfiFleetOverview?
    public var localBootstrap: FfiLocalBootstrapStatus? { overview?.localBootstrap }
    public private(set) var hosts: [FfiHostCard] = []
    public private(set) var sidebar: FfiFleetSidebar?
    public private(set) var hostDetailsById: [String: FfiHostDetail] = [:]
    /// Narrow deduplicated per-host projections so Failover/Status docks never subscribe to
    /// `hostDetailsById` (which mutates whenever any sibling agent on the host changes).
    public private(set) var quotasByHostId: [String: [FfiProviderQuota]] = [:]
    public private(set) var connectionStateByHostId: [String: FfiConnectionState] = [:]
    public private(set) var accountSlotsSnapshotByHostId: [String: FfiAccountSlotsSnapshot] = [:]
    public private(set) var accountSlotsJsonByHostId: [String: String] = [:]
    public private(set) var totalPendingApprovals: UInt32 = 0
    public private(set) var isRefreshingFleet: Bool = false
    public private(set) var lastFleetRevision: UInt64 = 0
    public private(set) var lastSidebarRevision: UInt64 = 0
    /// Monotonic snapshot counters bumped strictly when `sidebar`, `hosts`, or `hostDetailsById`
    /// actually mutate (including same-revision search/filter refreshes and quiet read updates).
    public private(set) var sidebarSnapshotVersion: UInt64 = 0
    public private(set) var hostsVersion: UInt64 = 0
    public private(set) var hostDetailsVersion: UInt64 = 0

    public var selectedHostId: String?
    public var selectedAgentId: String?
    public var activeCwd: String?
    public var sort: FfiSidebarProjectSort = .recent
    public var filter: FfiSidebarThreadFilter = .all
    public var searchQuery: String = ""

    private struct HostDetailFlight {
        var task: Task<Void, Never>
        var pendingTrailingLane: OrbitCoreLane?
        var activeWaiters: Set<UInt64>
    }

    private struct SidebarFlight {
        var task: Task<Void, Never>
        var pendingTrailingLane: OrbitCoreLane?
        var activeWaiters: Set<UInt64>
    }

    @ObservationIgnored
    private var overviewGeneration: UInt64 = 0
    @ObservationIgnored
    private var sidebarGeneration: UInt64 = 0
    @ObservationIgnored
    private var sidebarFlight: SidebarFlight?
    @ObservationIgnored
    private var sidebarWaiterSeed: UInt64 = 0
    @ObservationIgnored
    private var sidebarEpoch: UInt64 = 0
    @ObservationIgnored
    private var hostDetailFlightsByHost: [String: HostDetailFlight] = [:]
    @ObservationIgnored
    private var hostDetailWaiterSeed: UInt64 = 0
    @ObservationIgnored
    private var hostDetailEpoch: UInt64 = 0
    @ObservationIgnored
    private var latestActivityByScope: [OrbitSessionScopeKey: OrbitAgentActivityWatermark] = [:]
    @ObservationIgnored
    private static var nextCacheInstanceId: UInt64 = 1
    @ObservationIgnored
    public let cacheInstanceId: UInt64
    @ObservationIgnored
    private var cachedHostsByIdStorage: [String: FfiHostCard] = [:]
    @ObservationIgnored
    private var cachedHostsByIdVersion: UInt64 = .max

    public init() {
        self.cacheInstanceId = Self.nextCacheInstanceId
        Self.nextCacheInstanceId &+= 1
    }

    /// Cached `[hostId: FfiHostCard]` lookup rebuilt strictly when `hostsVersion` changes.
    public var hostsById: [String: FfiHostCard] {
        let currentVersion = hostsVersion
        if cachedHostsByIdVersion != currentVersion {
            cachedHostsByIdStorage = Dictionary(uniqueKeysWithValues: hosts.map { ($0.hostId, $0) })
            cachedHostsByIdVersion = currentVersion
        }
        return cachedHostsByIdStorage
    }

    public var snapshotToken: OrbitFleetSnapshotToken {
        OrbitFleetSnapshotToken(
            instanceId: cacheInstanceId,
            hostDetailsVersion: hostDetailsVersion,
            hostsVersion: hostsVersion
        )
    }

    /// Non-observing lookup of the latest `(latestSeq, updatedAtRfc3339)` seen for `(hostId, agentId)`.
    public func latestActivityWatermark(hostId: String, agentId: String) -> OrbitAgentActivityWatermark? {
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        guard scope.isValid else { return nil }
        return latestActivityByScope[scope]
    }

    public func latestActivityWatermark(for scope: OrbitSessionScopeKey) -> OrbitAgentActivityWatermark? {
        guard scope.isValid else { return nil }
        return latestActivityByScope[scope]
    }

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

    /// Compares two `FfiAgentCard` values structurally, ignoring ONLY per-token `latestSeq` and
    /// `updatedAtRfc3339` bumps while comparing all structural state (`agentId`, `provider`,
    /// `statusLabel`, `isRunning`, `isForegroundRunning`, `isAwaitingPermission`, `attentionLabel`,
    /// `title`, `cwd`, `model`, `effort`, `mode`, `workspaceId`, `parentAgentId`, `queuedPrompts`,
    /// `isUnread`, `seenSeq`, `isPinned`, `archivedAtRfc3339`, `activityState`, `foregroundPhase`, etc.).
    public static func agentCardEqualsStructurally(_ lhs: FfiAgentCard, _ rhs: FfiAgentCard) -> Bool {
        var normalized = lhs
        normalized.latestSeq = rhs.latestSeq
        normalized.updatedAtRfc3339 = rhs.updatedAtRfc3339
        return normalized == rhs
    }

    public static func agentCardsEqualStructurally(_ lhs: [FfiAgentCard], _ rhs: [FfiAgentCard]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for idx in lhs.indices where !agentCardEqualsStructurally(lhs[idx], rhs[idx]) {
            return false
        }
        return true
    }

    private static func conversationEqualsStructurally(
        _ lhs: FfiSidebarConversation,
        _ rhs: FfiSidebarConversation
    ) -> Bool {
        lhs.hostId == rhs.hostId
            && lhs.isWorktree == rhs.isWorktree
            && lhs.isPinned == rhs.isPinned
            && lhs.isUnread == rhs.isUnread
            && lhs.seenSeq == rhs.seenSeq
            && agentCardEqualsStructurally(lhs.agent, rhs.agent)
    }

    private static func conversationsEqualStructurally(
        _ lhs: [FfiSidebarConversation],
        _ rhs: [FfiSidebarConversation]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for idx in lhs.indices where !conversationEqualsStructurally(lhs[idx], rhs[idx]) {
            return false
        }
        return true
    }

    private static func workspaceGroupEqualsStructurally(
        _ lhs: FfiSidebarWorkspaceGroup,
        _ rhs: FfiSidebarWorkspaceGroup
    ) -> Bool {
        guard conversationsEqualStructurally(lhs.conversations, rhs.conversations) else {
            return false
        }
        var a = lhs
        var b = rhs
        a.conversations = []
        b.conversations = []
        return a == b
    }

    private static func projectGroupEqualsStructurally(
        _ lhs: FfiSidebarProjectGroup,
        _ rhs: FfiSidebarProjectGroup
    ) -> Bool {
        guard lhs.workspaces.count == rhs.workspaces.count,
              conversationsEqualStructurally(lhs.conversations, rhs.conversations),
              conversationsEqualStructurally(lhs.unclassifiedConversations, rhs.unclassifiedConversations) else {
            return false
        }
        for idx in lhs.workspaces.indices where !workspaceGroupEqualsStructurally(lhs.workspaces[idx], rhs.workspaces[idx]) {
            return false
        }
        var a = lhs
        var b = rhs
        // `sortWeightMs` tracks `max(conv.agent.updatedAtRfc3339)` in `orbit-client-core/src/sidebar.rs`;
        // actual project reordering is already detected by element order across `projects[0..<count]`.
        a.sortWeightMs = b.sortWeightMs
        a.conversations = []
        b.conversations = []
        a.unclassifiedConversations = []
        b.unclassifiedConversations = []
        a.workspaces = []
        b.workspaces = []
        return a == b
    }

    public static func overviewEqualsIgnoringRevision(_ lhs: FfiFleetOverview?, _ rhs: FfiFleetOverview) -> Bool {
        guard var old = lhs else { return false }
        old.revision = rhs.revision
        return old == rhs
    }

    public static func sidebarEqualsIgnoringRevision(_ lhs: FfiFleetSidebar?, _ rhs: FfiFleetSidebar) -> Bool {
        guard let old = lhs else { return false }
        guard old.sort == rhs.sort,
              old.filter == rhs.filter,
              old.projects.count == rhs.projects.count,
              old.launchpadProjects == rhs.launchpadProjects,
              conversationsEqualStructurally(old.needsAttention, rhs.needsAttention),
              conversationsEqualStructurally(old.pinnedConversations, rhs.pinnedConversations) else {
            return false
        }
        for idx in old.projects.indices where !projectGroupEqualsStructurally(old.projects[idx], rhs.projects[idx]) {
            return false
        }
        return true
    }

    public static func hostDetailEqualsIgnoringRevision(_ lhs: FfiHostDetail?, _ rhs: FfiHostDetail) -> Bool {
        guard let old = lhs else { return false }
        guard agentCardsEqualStructurally(old.agents, rhs.agents),
              agentCardsEqualStructurally(old.archivedAgents, rhs.archivedAgents) else {
            return false
        }
        var a = old
        var b = rhs
        a.revision = b.revision
        a.agents = []
        b.agents = []
        a.archivedAgents = []
        b.archivedAgents = []
        return a == b
    }

    private func recordAgentWatermark(hostId: String, card: FfiAgentCard) {
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: card.agentId)
        guard scope.isValid else { return }
        if let existing = latestActivityByScope[scope], existing.latestSeq > card.latestSeq {
            return
        }
        latestActivityByScope[scope] = OrbitAgentActivityWatermark(
            latestSeq: card.latestSeq,
            updatedAtRfc3339: card.updatedAtRfc3339
        )
    }

    private func recordSidebarWatermarks(_ next: FfiFleetSidebar) {
        for conv in next.needsAttention {
            recordAgentWatermark(hostId: conv.hostId, card: conv.agent)
        }
        for conv in next.pinnedConversations {
            recordAgentWatermark(hostId: conv.hostId, card: conv.agent)
        }
        for project in next.projects {
            for conv in project.conversations {
                recordAgentWatermark(hostId: conv.hostId, card: conv.agent)
            }
            for conv in project.unclassifiedConversations {
                recordAgentWatermark(hostId: conv.hostId, card: conv.agent)
            }
            for ws in project.workspaces {
                for conv in ws.conversations {
                    recordAgentWatermark(hostId: conv.hostId, card: conv.agent)
                }
            }
        }
    }

    private func recordHostDetailWatermarks(_ detail: FfiHostDetail, hostId: String) {
        let normalizedHostId = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        var liveScopes = Set<OrbitSessionScopeKey>()
        liveScopes.reserveCapacity(detail.agents.count + detail.archivedAgents.count)
        for card in detail.agents {
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: card.agentId)
            if scope.isValid {
                liveScopes.insert(scope)
                recordAgentWatermark(hostId: hostId, card: card)
            }
        }
        for card in detail.archivedAgents {
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: card.agentId)
            if scope.isValid {
                liveScopes.insert(scope)
                recordAgentWatermark(hostId: hostId, card: card)
            }
        }
        if !normalizedHostId.isEmpty,
           latestActivityByScope.keys.contains(where: { $0.hostId == normalizedHostId && !liveScopes.contains($0) }) {
            latestActivityByScope = latestActivityByScope.filter { key, _ in
                key.hostId != normalizedHostId || liveScopes.contains(key)
            }
        }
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
        let liveIds = Set(next.hosts.map(\.hostId))
        if !hostDetailsById.isEmpty {
            if hostDetailsById.keys.contains(where: { !liveIds.contains($0) }) {
                hostDetailsById = hostDetailsById.filter { liveIds.contains($0.key) }
                hostDetailsVersion &+= 1
            }
        }
        if !quotasByHostId.isEmpty,
           quotasByHostId.keys.contains(where: { !liveIds.contains($0) }) {
            quotasByHostId = quotasByHostId.filter { liveIds.contains($0.key) }
        }
        if !connectionStateByHostId.isEmpty,
           connectionStateByHostId.keys.contains(where: { !liveIds.contains($0) }) {
            connectionStateByHostId = connectionStateByHostId.filter { liveIds.contains($0.key) }
        }
        if !accountSlotsSnapshotByHostId.isEmpty,
           accountSlotsSnapshotByHostId.keys.contains(where: { !liveIds.contains($0) }) {
            accountSlotsSnapshotByHostId = accountSlotsSnapshotByHostId.filter { liveIds.contains($0.key) }
        }
        if !accountSlotsJsonByHostId.isEmpty,
           accountSlotsJsonByHostId.keys.contains(where: { !liveIds.contains($0) }) {
            accountSlotsJsonByHostId = accountSlotsJsonByHostId.filter { liveIds.contains($0.key) }
        }
        if !latestActivityByScope.isEmpty,
           latestActivityByScope.keys.contains(where: { !liveIds.contains($0.hostId) }) {
            latestActivityByScope = latestActivityByScope.filter { liveIds.contains($0.key.hostId) }
        }
    }

    public func applySidebar(_ next: FfiFleetSidebar) {
        recordSidebarWatermarks(next)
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
        recordHostDetailWatermarks(detail, hostId: hostId)
        if quotasByHostId[hostId] != detail.quotas {
            quotasByHostId[hostId] = detail.quotas
        }
        if connectionStateByHostId[hostId] != detail.host.connectionState {
            connectionStateByHostId[hostId] = detail.host.connectionState
        }
        if let typedSlots = detail.accountSlotsSnapshot {
            if accountSlotsSnapshotByHostId[hostId] != typedSlots {
                accountSlotsSnapshotByHostId[hostId] = typedSlots
            }
        } else if accountSlotsSnapshotByHostId[hostId] != nil {
            accountSlotsSnapshotByHostId.removeValue(forKey: hostId)
        }
        if let slotsJson = detail.accountSlotsSnapshotJson, !slotsJson.isEmpty {
            if accountSlotsJsonByHostId[hostId] != slotsJson {
                accountSlotsJsonByHostId[hostId] = slotsJson
            }
        } else if accountSlotsJsonByHostId[hostId] != nil {
            accountSlotsJsonByHostId.removeValue(forKey: hostId)
        }
        if !Self.hostDetailEqualsIgnoringRevision(hostDetailsById[hostId], detail) {
            hostDetailsById[hostId] = detail
            hostDetailsVersion &+= 1
        }
    }

    /// Pulls `fleetOverview()` off the main thread with stale-response and cancellation suppression.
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

        guard let fetched = await executor.runCancellable(lane: lane, {
            core.fleetOverview()
        }) else {
            return
        }
        guard !Task.isCancelled, overviewGeneration == gen else { return }
        applyOverview(fetched)
    }

    private func detachSidebarWaiter(_ waiterId: UInt64, epoch: UInt64) {
        guard sidebarEpoch == epoch, var flight = sidebarFlight else {
            return
        }
        flight.activeWaiters.remove(waiterId)
        if flight.activeWaiters.isEmpty {
            flight.task.cancel()
            sidebarFlight = nil
        } else {
            sidebarFlight = flight
        }
    }

    /// Pulls `fleetSidebar(...)` off the main thread with single-flight coalescing
    /// (plus at most one trailing catch-up pull when concurrent invalidations or filter
    /// changes arrive mid-flight), mirroring `refreshHostDetail`.
    public func refreshSidebar(
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        lane: OrbitCoreLane = .userInitiated
    ) async {
        guard !Task.isCancelled else { return }
        sidebarWaiterSeed &+= 1
        let waiterId = sidebarWaiterSeed
        let capturedEpoch = sidebarEpoch

        if var existing = sidebarFlight {
            existing.pendingTrailingLane = existing.pendingTrailingLane
                .map { Self.higherPriorityLane($0, lane) } ?? lane
            existing.activeWaiters.insert(waiterId)
            sidebarFlight = existing
            let sharedTask = existing.task
            await withTaskCancellationHandler {
                await sharedTask.value
            } onCancel: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.detachSidebarWaiter(waiterId, epoch: capturedEpoch)
                }
            }
            if sidebarEpoch == capturedEpoch, var current = sidebarFlight {
                current.activeWaiters.remove(waiterId)
                if !current.activeWaiters.isEmpty {
                    sidebarFlight = current
                }
            }
            return
        }

        let flightTask = Task { @MainActor [weak self] in
            var currentLane = lane
            while !Task.isCancelled, let self, self.sidebarEpoch == capturedEpoch {
                self.sidebarGeneration &+= 1
                let gen = self.sidebarGeneration
                let capturedSort = self.sort
                let capturedFilter = self.filter
                let capturedQuery = self.searchQuery
                let capturedHostId = self.selectedHostId
                let capturedAgentId = self.selectedAgentId
                let capturedCwd = self.activeCwd

                let fetched = await executor.runCancellable(lane: currentLane, {
                    core.fleetSidebar(
                        sort: capturedSort,
                        filter: capturedFilter,
                        query: capturedQuery,
                        activeHostId: capturedHostId,
                        activeAgentId: capturedAgentId,
                        activeCwd: capturedCwd
                    )
                })
                guard !Task.isCancelled, self.sidebarEpoch == capturedEpoch else { break }
                if let fetched, self.sidebarGeneration == gen {
                    self.applySidebar(fetched)
                }
                if var flight = self.sidebarFlight,
                   let nextLane = flight.pendingTrailingLane {
                    flight.pendingTrailingLane = nil
                    self.sidebarFlight = flight
                    currentLane = nextLane
                    continue
                }
                break
            }
            if let self, self.sidebarEpoch == capturedEpoch {
                self.sidebarFlight = nil
            }
        }

        sidebarFlight = SidebarFlight(
            task: flightTask,
            pendingTrailingLane: nil,
            activeWaiters: [waiterId]
        )

        await withTaskCancellationHandler {
            await flightTask.value
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.detachSidebarWaiter(waiterId, epoch: capturedEpoch)
            }
        }
    }

    private enum HostDetailPullOutcome: Sendable {
        case loaded(FfiHostDetail?)
    }

    private static func higherPriorityLane(_ lhs: OrbitCoreLane, _ rhs: OrbitCoreLane) -> OrbitCoreLane {
        func rank(_ lane: OrbitCoreLane) -> Int {
            switch lane {
            case .userInteractive, .terminalInput: return 3
            case .localStore: return 2
            case .userInitiated: return 1
            case .utility: return 0
            }
        }
        return rank(lhs) >= rank(rhs) ? lhs : rhs
    }

    private func detachHostDetailWaiter(_ waiterId: UInt64, forHostId hostId: String, epoch: UInt64) {
        guard hostDetailEpoch == epoch, var flight = hostDetailFlightsByHost[hostId] else {
            return
        }
        flight.activeWaiters.remove(waiterId)
        if flight.activeWaiters.isEmpty {
            flight.task.cancel()
            hostDetailFlightsByHost.removeValue(forKey: hostId)
        } else {
            hostDetailFlightsByHost[hostId] = flight
        }
    }

    /// Pulls `hostDetail(hostId:)` off the main thread with per-host single-flight coalescing
    /// (plus at most one trailing catch-up pull when concurrent invalidations arrive mid-flight).
    public func refreshHostDetail(
        hostId: String,
        core: OrbitMobileCoreProtocol,
        executor: OrbitCoreExecutor = .shared,
        lane: OrbitCoreLane = .userInitiated
    ) async {
        guard !hostId.isEmpty, !Task.isCancelled else { return }
        hostDetailWaiterSeed &+= 1
        let waiterId = hostDetailWaiterSeed
        let capturedEpoch = hostDetailEpoch

        if var existing = hostDetailFlightsByHost[hostId] {
            existing.pendingTrailingLane = existing.pendingTrailingLane
                .map { Self.higherPriorityLane($0, lane) } ?? lane
            existing.activeWaiters.insert(waiterId)
            hostDetailFlightsByHost[hostId] = existing
            let sharedTask = existing.task
            await withTaskCancellationHandler {
                await sharedTask.value
            } onCancel: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.detachHostDetailWaiter(waiterId, forHostId: hostId, epoch: capturedEpoch)
                }
            }
            if hostDetailEpoch == capturedEpoch, var current = hostDetailFlightsByHost[hostId] {
                current.activeWaiters.remove(waiterId)
                if !current.activeWaiters.isEmpty {
                    hostDetailFlightsByHost[hostId] = current
                }
            }
            return
        }

        let flightTask = Task { @MainActor [weak self] in
            var currentLane = lane
            while !Task.isCancelled, let self, self.hostDetailEpoch == capturedEpoch {
                let outcome = await executor.runCancellable(lane: currentLane, {
                    HostDetailPullOutcome.loaded(core.hostDetail(hostId: hostId))
                })
                guard !Task.isCancelled, self.hostDetailEpoch == capturedEpoch else { break }
                if let outcome {
                    switch outcome {
                    case let .loaded(.some(fetched)):
                        self.applyHostDetail(fetched, forHostId: hostId)
                    case .loaded(.none):
                        if self.hostDetailsById[hostId] != nil {
                            self.hostDetailsById.removeValue(forKey: hostId)
                            self.hostDetailsVersion &+= 1
                        }
                        if self.quotasByHostId[hostId] != nil {
                            self.quotasByHostId.removeValue(forKey: hostId)
                        }
                        if self.connectionStateByHostId[hostId] != nil {
                            self.connectionStateByHostId.removeValue(forKey: hostId)
                        }
                        if self.accountSlotsSnapshotByHostId[hostId] != nil {
                            self.accountSlotsSnapshotByHostId.removeValue(forKey: hostId)
                        }
                        if self.accountSlotsJsonByHostId[hostId] != nil {
                            self.accountSlotsJsonByHostId.removeValue(forKey: hostId)
                        }
                    }
                }
                if var flight = self.hostDetailFlightsByHost[hostId],
                   let nextLane = flight.pendingTrailingLane {
                    flight.pendingTrailingLane = nil
                    self.hostDetailFlightsByHost[hostId] = flight
                    currentLane = nextLane
                    continue
                }
                break
            }
            if let self, self.hostDetailEpoch == capturedEpoch {
                self.hostDetailFlightsByHost.removeValue(forKey: hostId)
            }
        }

        hostDetailFlightsByHost[hostId] = HostDetailFlight(
            task: flightTask,
            pendingTrailingLane: nil,
            activeWaiters: [waiterId]
        )

        await withTaskCancellationHandler {
            await flightTask.value
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.detachHostDetailWaiter(waiterId, forHostId: hostId, epoch: capturedEpoch)
            }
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
        let hostIdRefreshSet = Set(batch.hosts.keys.filter { !$0.isEmpty })
        let hostIdsToRefresh = Array(hostIdRefreshSet)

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
        sidebarEpoch &+= 1
        sidebarFlight?.task.cancel()
        sidebarFlight = nil
        hostDetailEpoch &+= 1
        for flight in hostDetailFlightsByHost.values {
            flight.task.cancel()
        }
        hostDetailFlightsByHost.removeAll()
        latestActivityByScope.removeAll()
        overview = nil
        hosts = []
        sidebar = nil
        hostDetailsById = [:]
        quotasByHostId = [:]
        connectionStateByHostId = [:]
        accountSlotsSnapshotByHostId = [:]
        accountSlotsJsonByHostId = [:]
        totalPendingApprovals = 0
        lastFleetRevision = 0
        lastSidebarRevision = 0
        sidebarSnapshotVersion &+= 1
        hostsVersion &+= 1
        hostDetailsVersion &+= 1
        cachedHostsByIdStorage = [:]
        cachedHostsByIdVersion = .max
        isRefreshingFleet = false
        selectedHostId = nil
        selectedAgentId = nil
        activeCwd = nil
    }
}
