import Foundation
import Observation
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - Shared Observable Composer Domain Store (Scoped Drafts + Queue/Steer Delivery)

/// Canonical active-turn prompt delivery behavior shared across Apple clients (`queue | steer`).
public enum OrbitComposerDeliveryMode: String, CaseIterable, Codable, Equatable, Hashable, Identifiable, Sendable {
    case queue
    case steer

    public var id: String { rawValue }

    public static func fromStorage(_ raw: String?) -> OrbitComposerDeliveryMode {
        guard let raw else { return .queue }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "steer"
            ? .steer
            : .queue
    }

    public var ffiBehavior: FfiActiveTurnBehavior {
        switch self {
        case .queue: return .queue
        case .steer: return .steer
        }
    }

    public var ffiSendBehavior: FfiActiveTurnSendBehavior {
        switch self {
        case .queue: return .queue
        case .steer: return .steer
        }
    }

    public static func fromFfi(_ ffi: FfiActiveTurnSendBehavior) -> OrbitComposerDeliveryMode {
        switch ffi {
        case .queue: return .queue
        case .steer: return .steer
        }
    }

    /// Forces `.queue` whenever the agent is awaiting a pending permission or clarifying question.
    public static func resolveEffective(
        requested: OrbitComposerDeliveryMode,
        isAwaitingDecision: Bool
    ) -> OrbitComposerDeliveryMode {
        isAwaitingDecision ? .queue : requested
    }
}

/// Compact scoped draft envelope persisted in Rust SQLite (`getComposerDraft` / `setComposerDraft`),
/// bounded to 64 KiB UTF-8 text (enforced on BOTH `init` and `Decodable`) and pruned after 30 days.
public struct OrbitComposerDraftRecord: Codable, Equatable, Sendable {
    public static let currentVersion: Int = 1
    public static let maxTextBytes: Int = 64 * 1024
    public static let ttlMs: Int64 = 30 * 24 * 60 * 60 * 1000

    public var version: Int
    public var text: String
    public var deliveryMode: OrbitComposerDeliveryMode
    public var slashDirectiveRaw: String?
    public var updatedAtMs: Int64

    public init(
        version: Int = OrbitComposerDraftRecord.currentVersion,
        text: String = "",
        deliveryMode: OrbitComposerDeliveryMode = .queue,
        slashDirectiveRaw: String? = nil,
        updatedAtMs: Int64 = 0
    ) {
        self.version = version
        self.text = Self.clampedUtf8(text, maxBytes: Self.maxTextBytes)
        self.deliveryMode = deliveryMode
        self.slashDirectiveRaw = slashDirectiveRaw
        self.updatedAtMs = updatedAtMs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        let rawText = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        let mode = try container.decodeIfPresent(OrbitComposerDeliveryMode.self, forKey: .deliveryMode) ?? .queue
        let directive = try container.decodeIfPresent(String.self, forKey: .slashDirectiveRaw)
        let updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        self.init(
            version: version,
            text: rawText,
            deliveryMode: mode,
            slashDirectiveRaw: directive,
            updatedAtMs: updatedAt
        )
    }

    public var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (slashDirectiveRaw?.isEmpty ?? true)
    }

    public func isExpired(nowMs: Int64) -> Bool {
        updatedAtMs > 0 && (nowMs - updatedAtMs) > Self.ttlMs
    }

    public static func clampedUtf8(_ raw: String, maxBytes: Int) -> String {
        guard raw.utf8.count > maxBytes else { return raw }
        var end = raw.startIndex
        var bytes = 0
        for ch in raw {
            let len = ch.utf8.count
            if bytes + len > maxBytes { break }
            bytes += len
            end = raw.index(after: end)
        }
        return String(raw[..<end])
    }
}

/// `@MainActor @Observable` composer domain store holding per-scope drafts, active delivery mode,
/// and serialized, race-free off-main-thread SQLite persistence.
@MainActor
@Observable
public final class OrbitComposerDomainStore {
    nonisolated public static let maxCachedScopes: Int = 64
    nonisolated public static let persistDebounceNs: UInt64 = 350_000_000

    public private(set) var activeDraftKey: String = ""
    public var text: String = "" {
        didSet {
            guard !isApplyingLoadedState, oldValue != text, !activeDraftKey.isEmpty else { return }
            bumpEditToken(forKey: activeDraftKey)
        }
    }
    public var deliveryMode: OrbitComposerDeliveryMode = .queue {
        didSet {
            guard !isApplyingLoadedState, oldValue != deliveryMode, !activeDraftKey.isEmpty else { return }
            bumpEditToken(forKey: activeDraftKey)
        }
    }
    public var slashDirectiveRaw: String? {
        didSet {
            guard !isApplyingLoadedState, oldValue != slashDirectiveRaw, !activeDraftKey.isEmpty else { return }
            bumpEditToken(forKey: activeDraftKey)
        }
    }
    public var isAwaitingDecision: Bool = false

    @ObservationIgnored
    private var isApplyingLoadedState: Bool = false
    @ObservationIgnored
    private var draftsByKey: [String: OrbitComposerDraftRecord] = [:]
    @ObservationIgnored
    private var editTokenByKey: [String: UInt64] = [:]
    @ObservationIgnored
    private var persistTask: Task<Void, Never>?
    @ObservationIgnored
    private var lastPersistenceTaskByKey: [String: (token: UInt64, task: Task<Void, Never>)] = [:]
    @ObservationIgnored
    private var persistenceTaskToken: UInt64 = 0
    @ObservationIgnored
    private let clockMs: () -> Int64

    public init(clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.clockMs = clockMs
    }

    public var effectiveDeliveryMode: OrbitComposerDeliveryMode {
        OrbitComposerDeliveryMode.resolveEffective(
            requested: deliveryMode,
            isAwaitingDecision: isAwaitingDecision
        )
    }

    public var canSubmit: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(slashDirectiveRaw?.isEmpty ?? true)
    }

    public static func draftKey(hostId: String?, agentId: String?) -> String {
        let hid = (hostId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let aid = (agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !hid.isEmpty, !aid.isEmpty {
            return "\(hid)::\(aid)"
        }
        if !hid.isEmpty {
            return "draft::\(hid)"
        }
        return ""
    }

    /// Switches composer scope cleanly:
    /// 1. Synchronously snapshots outgoing scope & updates `activeDraftKey` / fields BEFORE any `await`
    ///    so rapid `A -> B -> A` switches and immediate typing never race or drop edits.
    /// 2. Serializes outgoing SQLite flush per key so writes/deletes never reorder.
    /// 3. Guards async SQLite hydration with a per-scope `editToken` so stale disk loads never
    ///    clobber text typed while `.utility` was busy.
    public func switchScope(
        to draftKey: String,
        core: OrbitMobileCore? = nil,
        executor: OrbitCoreExecutor = .shared
    ) async {
        let normalized = draftKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized != activeDraftKey else { return }

        // 1. Synchronous outgoing snapshot + in-memory transition BEFORE any suspension point.
        let outgoingKey = activeDraftKey
        let outgoingSnapshot: OrbitComposerDraftRecord? = outgoingKey.isEmpty ? nil : currentRecord()
        if let outgoingSnapshot {
            saveInMemory(outgoingSnapshot, forKey: outgoingKey)
        }
        persistTask?.cancel()
        persistTask = nil

        activeDraftKey = normalized
        if normalized.isEmpty {
            applyLoadedFields(text: "", deliveryMode: .queue, slashDirectiveRaw: nil)
        } else if let cached = draftsByKey[normalized], !cached.isExpired(nowMs: clockMs()) {
            applyLoadedFields(
                text: cached.text,
                deliveryMode: cached.deliveryMode,
                slashDirectiveRaw: cached.slashDirectiveRaw
            )
            // Still enqueue outgoing persistence so disk stays durable.
            if let core, let outgoingSnapshot {
                enqueuePersistence(outgoingSnapshot, forKey: outgoingKey, core: core, executor: executor)
            }
            return
        } else {
            applyLoadedFields(text: "", deliveryMode: .queue, slashDirectiveRaw: nil)
        }

        // 2. Enqueue outgoing persistence in strict per-key FIFO order.
        if let core, let outgoingSnapshot {
            enqueuePersistence(outgoingSnapshot, forKey: outgoingKey, core: core, executor: executor)
        }

        guard !normalized.isEmpty, let core else { return }

        // 3. Hydrate uncached scope off the main thread, waiting for any prior SQLite op on this key
        //    and aborting if the user switched scope or started typing before hydration returned.
        let tokenAtLoadStart = editTokenByKey[normalized] ?? 0
        if let prior = lastPersistenceTaskByKey[normalized]?.task {
            await prior.value
        }
        guard activeDraftKey == normalized,
              (editTokenByKey[normalized] ?? 0) == tokenAtLoadStart else {
            return
        }

        let loadedJson: String? = await executor.run(lane: .utility) {
            try? core.getComposerDraft(draftKey: normalized)
        }
        guard activeDraftKey == normalized,
              (editTokenByKey[normalized] ?? 0) == tokenAtLoadStart,
              text.isEmpty,
              slashDirectiveRaw == nil else {
            return
        }
        guard let loadedJson,
              let data = loadedJson.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(OrbitComposerDraftRecord.self, from: data) else {
            return
        }
        if decoded.isExpired(nowMs: clockMs()) {
            draftsByKey.removeValue(forKey: normalized)
            enqueueDeletion(forKey: normalized, core: core, executor: executor)
            return
        }
        saveInMemory(decoded, forKey: normalized)
        applyLoadedFields(
            text: decoded.text,
            deliveryMode: decoded.deliveryMode,
            slashDirectiveRaw: decoded.slashDirectiveRaw
        )
    }

    /// Schedules debounced SQLite persistence for the active draft off the main thread.
    public func schedulePersist(
        core: OrbitMobileCore,
        executor: OrbitCoreExecutor = .shared
    ) {
        let key = activeDraftKey
        guard !key.isEmpty else { return }
        let snapshot = currentRecord()
        saveInMemory(snapshot, forKey: key)

        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.persistDebounceNs)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.enqueuePersistence(snapshot, forKey: key, core: core, executor: executor)
        }
    }

    /// Clears the active draft after a prompt is submitted, serialized strictly after any in-flight
    /// writes for the same key so `deleteComposerDraft` can never be overwritten by an older write.
    public func clearActiveDraft(
        core: OrbitMobileCore? = nil,
        executor: OrbitCoreExecutor = .shared
    ) {
        clearDraft(forKey: activeDraftKey, core: core, executor: executor)
    }

    /// Clears a specific draft key (safe to call post-`await` even if the user switched sessions
    /// while a remote submit was in flight: never clobbers a newly selected scope's text).
    public func clearDraft(
        forKey key: String,
        core: OrbitMobileCore? = nil,
        executor: OrbitCoreExecutor = .shared
    ) {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.isEmpty {
            bumpEditToken(forKey: normalized)
            draftsByKey.removeValue(forKey: normalized)
        }
        if activeDraftKey == normalized {
            applyLoadedFields(text: "", deliveryMode: deliveryMode, slashDirectiveRaw: nil)
            persistTask?.cancel()
            persistTask = nil
        }
        if let core, !normalized.isEmpty {
            enqueueDeletion(forKey: normalized, core: core, executor: executor)
        }
    }

    private func bumpEditToken(forKey key: String) {
        editTokenByKey[key] = (editTokenByKey[key] ?? 0) &+ 1
    }

    private func currentRecord() -> OrbitComposerDraftRecord {
        OrbitComposerDraftRecord(
            text: text,
            deliveryMode: deliveryMode,
            slashDirectiveRaw: slashDirectiveRaw,
            updatedAtMs: clockMs()
        )
    }

    private func applyLoadedFields(
        text nextText: String,
        deliveryMode nextMode: OrbitComposerDeliveryMode,
        slashDirectiveRaw nextDirective: String?
    ) {
        isApplyingLoadedState = true
        defer { isApplyingLoadedState = false }
        text = nextText
        deliveryMode = nextMode
        slashDirectiveRaw = nextDirective
    }

    private func saveInMemory(_ record: OrbitComposerDraftRecord, forKey key: String) {
        if record.isEmpty {
            draftsByKey.removeValue(forKey: key)
            return
        }
        draftsByKey[key] = record
        if draftsByKey.count > Self.maxCachedScopes {
            let sorted = draftsByKey
                .filter { $0.key != activeDraftKey }
                .sorted { $0.value.updatedAtMs < $1.value.updatedAtMs }
            let overflow = draftsByKey.count - Self.maxCachedScopes
            for entry in sorted.prefix(overflow) {
                draftsByKey.removeValue(forKey: entry.key)
            }
        }
    }

    private func enqueuePersistence(
        _ record: OrbitComposerDraftRecord,
        forKey key: String,
        core: OrbitMobileCore,
        executor: OrbitCoreExecutor
    ) {
        if record.isEmpty {
            enqueueDeletion(forKey: key, core: core, executor: executor)
            return
        }
        guard let encoded = try? JSONEncoder().encode(record),
              let json = String(data: encoded, encoding: .utf8) else {
            return
        }
        persistenceTaskToken &+= 1
        let myToken = persistenceTaskToken
        let previous = lastPersistenceTaskByKey[key]?.task
        let next = Task { @MainActor [weak self] in
            if let previous { await previous.value }
            await executor.run(lane: .utility) {
                try? core.setComposerDraft(draftKey: key, draftJson: json)
            }
            if let self, self.lastPersistenceTaskByKey[key]?.token == myToken {
                self.lastPersistenceTaskByKey.removeValue(forKey: key)
            }
        }
        lastPersistenceTaskByKey[key] = (myToken, next)
    }

    private func enqueueDeletion(
        forKey key: String,
        core: OrbitMobileCore,
        executor: OrbitCoreExecutor
    ) {
        persistenceTaskToken &+= 1
        let myToken = persistenceTaskToken
        let previous = lastPersistenceTaskByKey[key]?.task
        let next = Task { @MainActor [weak self] in
            if let previous { await previous.value }
            await executor.run(lane: .utility) {
                try? core.deleteComposerDraft(draftKey: key)
            }
            if let self, self.lastPersistenceTaskByKey[key]?.token == myToken {
                self.lastPersistenceTaskByKey.removeValue(forKey: key)
            }
        }
        lastPersistenceTaskByKey[key] = (myToken, next)
    }
}
