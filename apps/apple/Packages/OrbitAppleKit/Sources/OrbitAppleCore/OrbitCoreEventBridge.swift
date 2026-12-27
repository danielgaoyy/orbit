import Foundation
import OrbitAppleLogic
import OrbitCoreFFI
import os

// MARK: - Non-Blocking Pull-on-Notify Event Coalescer (`apple-native-client-rfc.md` §3.3)

/// Coalesced batch of lightweight invalidations drained from `OrbitCoreEventBridge`.
public struct OrbitCoreInvalidationBatch: Equatable, Sendable {
    public var fleetRevision: UInt64?
    public var uiPreferencesRevision: UInt64?
    public var hosts: [String: UInt64]
    public var timelines: [TimelineKey: UInt64]
    public var gitWorkspaces: [GitKey: UInt64]
    public var terminals: [TerminalKey: UInt64]
    public var composerDrafts: [DraftKey: UInt64]

    public struct TimelineKey: Equatable, Hashable, Sendable {
        public let hostId: String
        public let agentId: String
        public init(hostId: String, agentId: String) {
            self.hostId = hostId
            self.agentId = agentId
        }
    }

    public struct GitKey: Equatable, Hashable, Sendable {
        public let hostId: String
        public let cwd: String
        public init(hostId: String, cwd: String) {
            self.hostId = hostId
            self.cwd = cwd
        }
    }

    public struct TerminalKey: Equatable, Hashable, Sendable {
        public let hostId: String
        public let slot: UInt8
        public init(hostId: String, slot: UInt8) {
            self.hostId = hostId
            self.slot = slot
        }
    }

    public struct DraftKey: Equatable, Hashable, Sendable {
        public let hostId: String
        public let scopeKey: String
        public init(hostId: String, scopeKey: String) {
            self.hostId = hostId
            self.scopeKey = scopeKey
        }
    }

    public init() {
        self.fleetRevision = nil
        self.uiPreferencesRevision = nil
        self.hosts = [:]
        self.timelines = [:]
        self.gitWorkspaces = [:]
        self.terminals = [:]
        self.composerDrafts = [:]
    }

    public var isEmpty: Bool {
        fleetRevision == nil
            && uiPreferencesRevision == nil
            && hosts.isEmpty
            && timelines.isEmpty
            && gitWorkspaces.isEmpty
            && terminals.isEmpty
            && composerDrafts.isEmpty
    }

    public mutating func merge(_ event: FfiCoreEvent) {
        switch event {
        case let .fleetChanged(revision):
            fleetRevision = max(fleetRevision ?? 0, revision)
        case let .hostChanged(revision, hostId):
            hosts[hostId] = max(hosts[hostId] ?? 0, revision)
        case let .timelineChanged(revision, hostId, agentId):
            let key = TimelineKey(hostId: hostId, agentId: agentId)
            timelines[key] = max(timelines[key] ?? 0, revision)
        case let .gitChanged(revision, hostId, cwd):
            let key = GitKey(hostId: hostId, cwd: cwd)
            gitWorkspaces[key] = max(gitWorkspaces[key] ?? 0, revision)
        case let .terminalChanged(revision, hostId, slot):
            let key = TerminalKey(hostId: hostId, slot: slot)
            terminals[key] = max(terminals[key] ?? 0, revision)
        case let .composerDraftChanged(revision, hostId, scopeKey):
            let key = DraftKey(hostId: hostId, scopeKey: scopeKey)
            composerDrafts[key] = max(composerDrafts[key] ?? 0, revision)
        case let .uiPreferencesChanged(revision):
            uiPreferencesRevision = max(uiPreferencesRevision ?? 0, revision)
        }
    }
}

/// Strictly non-blocking `MobileCoreListener` implementation.
///
/// Rust's `OrbitAppCore::emit()` invokes `onCoreEvent` synchronously on the emitting Tokio worker
/// thread. This bridge ONLY merges the invalidation into an `OSAllocatedUnfairLock`-guarded batch
/// and schedules a single async wake on `@MainActor` — NEVER calling `DispatchQueue.main.sync`
/// and NEVER re-entering `OrbitMobileCore` synchronously!
public final class OrbitCoreEventBridge: MobileCoreListener, @unchecked Sendable {
    /// ~8ms (120Hz frame) trailing burst coalescing window after an immediate leading drain.
    nonisolated public static let defaultCoalesceWindowNs: UInt64 = 8_000_000

    private enum WakeSchedule: Equatable {
        case none
        case immediate
        case delayed(nanoseconds: UInt64)
    }

    private struct State {
        var pending = OrbitCoreInvalidationBatch()
        var wakeScheduled = false
        var stopped = false
        var lastDrainUptimeNs: UInt64 = 0
    }

    public let coalesceWindowNs: UInt64
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let onDrain: @MainActor @Sendable (OrbitCoreInvalidationBatch) -> Void

    private static let registerLargeStackWorkersOnce: Void = {
        OrbitCoreExecutor.registerThreadInitHook {
            orbitMarkCurrentThreadLargeStack()
        }
    }()

    public init(
        coalesceWindowNs: UInt64 = OrbitCoreEventBridge.defaultCoalesceWindowNs,
        onDrain: @escaping @MainActor @Sendable (OrbitCoreInvalidationBatch) -> Void
    ) {
        _ = Self.registerLargeStackWorkersOnce
        self.coalesceWindowNs = coalesceWindowNs
        self.onDrain = onDrain
    }

    public func onCoreEvent(event: FfiCoreEvent) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let wake: WakeSchedule = state.withLock { st in
            guard !st.stopped else { return .none }
            st.pending.merge(event)
            guard !st.wakeScheduled else { return .none }
            st.wakeScheduled = true
            if coalesceWindowNs > 0,
               st.lastDrainUptimeNs > 0,
               nowNs >= st.lastDrainUptimeNs,
               (nowNs - st.lastDrainUptimeNs) < coalesceWindowNs {
                let remainingNs = coalesceWindowNs - (nowNs - st.lastDrainUptimeNs)
                return .delayed(nanoseconds: remainingNs)
            }
            return .immediate
        }
        switch wake {
        case .none:
            return
        case .immediate:
            DispatchQueue.main.async { [weak self] in
                self?.drainOnMain()
            }
        case let .delayed(nanoseconds):
            // Clamp only against Int/DispatchTime arithmetic overflow while honoring
            // caller-configured coalesce windows (including windows > 100ms).
            let clampedNs = Int(min(nanoseconds, UInt64(Int.max / 2)))
            DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(clampedNs)) { [weak self] in
                self?.drainOnMain()
            }
        }
    }

    public func stop() {
        state.withLock { st in
            st.stopped = true
            st.pending = OrbitCoreInvalidationBatch()
            st.wakeScheduled = false
        }
    }

    @MainActor
    private func drainOnMain() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let batch: OrbitCoreInvalidationBatch? = state.withLock { st in
            st.wakeScheduled = false
            guard !st.stopped, !st.pending.isEmpty else { return nil }
            st.lastDrainUptimeNs = nowNs
            let out = st.pending
            st.pending = OrbitCoreInvalidationBatch()
            return out
        }
        if let batch {
            onDrain(batch)
        }
    }
}
