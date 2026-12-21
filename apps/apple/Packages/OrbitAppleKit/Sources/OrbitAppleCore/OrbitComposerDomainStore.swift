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
    public var inlineMentionsJson: String?
    public var pastedAttachmentsJson: String?
    public var diffQuotesJson: String?
    public var attachmentsJson: String?
    public var sideQuestionDraft: String?

    public init(
        version: Int = OrbitComposerDraftRecord.currentVersion,
        text: String = "",
        deliveryMode: OrbitComposerDeliveryMode = .queue,
        slashDirectiveRaw: String? = nil,
        updatedAtMs: Int64 = 0,
        inlineMentionsJson: String? = nil,
        pastedAttachmentsJson: String? = nil,
        diffQuotesJson: String? = nil,
        attachmentsJson: String? = nil,
        sideQuestionDraft: String? = nil
    ) {
        self.version = version
        self.text = Self.clampedUtf8(text, maxBytes: Self.maxTextBytes)
        self.deliveryMode = deliveryMode
        self.slashDirectiveRaw = slashDirectiveRaw
        self.updatedAtMs = updatedAtMs
        self.inlineMentionsJson = inlineMentionsJson
        self.pastedAttachmentsJson = pastedAttachmentsJson
        self.diffQuotesJson = diffQuotesJson
        self.attachmentsJson = attachmentsJson
        self.sideQuestionDraft = sideQuestionDraft.map { Self.clampedUtf8($0, maxBytes: Self.maxTextBytes) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        let rawText = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        let mode = try container.decodeIfPresent(OrbitComposerDeliveryMode.self, forKey: .deliveryMode) ?? .queue
        let directive = try container.decodeIfPresent(String.self, forKey: .slashDirectiveRaw)
        let updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
        let inlineMentionsJson = try container.decodeIfPresent(String.self, forKey: .inlineMentionsJson)
        let pastedAttachmentsJson = try container.decodeIfPresent(String.self, forKey: .pastedAttachmentsJson)
        let diffQuotesJson = try container.decodeIfPresent(String.self, forKey: .diffQuotesJson)
        let attachmentsJson = try container.decodeIfPresent(String.self, forKey: .attachmentsJson)
        let sideQuestionDraft = try container.decodeIfPresent(String.self, forKey: .sideQuestionDraft)
        self.init(
            version: version,
            text: rawText,
            deliveryMode: mode,
            slashDirectiveRaw: directive,
            updatedAtMs: updatedAt,
            inlineMentionsJson: inlineMentionsJson,
            pastedAttachmentsJson: pastedAttachmentsJson,
            diffQuotesJson: diffQuotesJson,
            attachmentsJson: attachmentsJson,
            sideQuestionDraft: sideQuestionDraft
        )
    }

    public var isEmpty: Bool {
        text.allSatisfy(\.isWhitespace)
            && (slashDirectiveRaw?.isEmpty ?? true)
            && Self.isEmptyJsonPayload(inlineMentionsJson)
            && Self.isEmptyJsonPayload(pastedAttachmentsJson)
            && Self.isEmptyJsonPayload(diffQuotesJson)
            && Self.isEmptyJsonPayload(attachmentsJson)
            && (sideQuestionDraft?.allSatisfy(\.isWhitespace) ?? true)
    }

    public static func isEmptyJsonPayload(_ raw: String?) -> Bool {
        guard let raw else { return true }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "[]" || trimmed == "{}"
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
/// prompt history, and serialized, race-free off-main-thread SQLite persistence.
@MainActor
@Observable
public final class OrbitComposerDomainStore {
    nonisolated public static let maxCachedScopes: Int = 64
    nonisolated public static let maxPromptHistoryEntries: Int = 64
    nonisolated public static let persistDebounceNs: UInt64 = 350_000_000
    nonisolated public static let newSessionWireScope: String = "__draft__"

    public private(set) var activeDraftKey: String = ""
    /// True strictly when `text` contains at least one non-whitespace character.
    /// Mutates ONLY on `false <-> true` transitions so Composer toolbars observing
    /// `hasNonWhitespaceText` never invalidate on every typed character.
    public private(set) var hasNonWhitespaceText: Bool = false
    /// Lightweight set of draft keys currently containing non-empty content.
    /// Mutates STRICTLY on empty <-> non-empty transitions so typing characters never triggers
    /// sidebar or fleet list re-renders.
    public private(set) var nonEmptyDraftKeys: Set<String> = []
    /// Chronological submitted prompt history (oldest -> newest, capped at 64 entries,
    /// deduplicating consecutive identical submissions).
    public private(set) var promptHistory: [String] = []

    public var text: String = "" {
        didSet {
            syncHasNonWhitespaceText()
            guard !isApplyingLoadedState, oldValue != text, !activeDraftKey.isEmpty else { return }
            remoteOriginByKey[activeDraftKey] = false
            bumpEditToken(forKey: activeDraftKey)
            syncActiveNonEmptyDraftState()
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
            syncActiveNonEmptyDraftState()
        }
    }
    public var inlineMentionsJson: String? {
        didSet {
            guard !isApplyingLoadedState, oldValue != inlineMentionsJson, !activeDraftKey.isEmpty else { return }
            bumpEditToken(forKey: activeDraftKey)
            syncActiveNonEmptyDraftState()
        }
    }
    public var pastedAttachmentsJson: String? {
        didSet {
            guard !isApplyingLoadedState, oldValue != pastedAttachmentsJson, !activeDraftKey.isEmpty else { return }
            bumpEditToken(forKey: activeDraftKey)
            syncActiveNonEmptyDraftState()
        }
    }
    public var diffQuotesJson: String? {
        didSet {
            guard !isApplyingLoadedState, oldValue != diffQuotesJson, !activeDraftKey.isEmpty else { return }
            bumpEditToken(forKey: activeDraftKey)
            syncActiveNonEmptyDraftState()
        }
    }
    public var attachmentsJson: String? {
        didSet {
            guard !isApplyingLoadedState, oldValue != attachmentsJson, !activeDraftKey.isEmpty else { return }
            bumpEditToken(forKey: activeDraftKey)
            syncActiveNonEmptyDraftState()
        }
    }
    public var sideQuestionDraft: String? {
        didSet {
            guard !isApplyingLoadedState, oldValue != sideQuestionDraft, !activeDraftKey.isEmpty else { return }
            bumpEditToken(forKey: activeDraftKey)
            syncActiveNonEmptyDraftState()
        }
    }
    public var isAwaitingDecision: Bool = false

    @ObservationIgnored
    private var isApplyingLoadedState: Bool = false
    @ObservationIgnored
    private var unhydratedScopeKey: String?
    @ObservationIgnored
    private var draftsByKey: [String: OrbitComposerDraftRecord] = [:]
    @ObservationIgnored
    private var remoteOriginByKey: [String: Bool] = [:]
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
        hasNonWhitespaceText
            || !(slashDirectiveRaw?.isEmpty ?? true)
            || !OrbitComposerDraftRecord.isEmptyJsonPayload(attachmentsJson)
            || !OrbitComposerDraftRecord.isEmptyJsonPayload(pastedAttachmentsJson)
            || !OrbitComposerDraftRecord.isEmptyJsonPayload(diffQuotesJson)
    }

    /// Monotonic per-scope local/remote mutation token so callers can CAS-guard async remote draft
    /// pulls against concurrent local typing.
    public func currentEditToken(forKey key: String) -> UInt64 {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return 0 }
        return editTokenByKey[normalized] ?? 0
    }

    /// Records a submitted user prompt in `promptHistory` (capped at 64 entries, skipping blank
    /// inputs and deduplicating consecutive identical submissions).
    public func recordSubmittedPrompt(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if promptHistory.last == trimmed {
            return
        }
        var updated = promptHistory
        updated.append(trimmed)
        if updated.count > Self.maxPromptHistoryEntries {
            updated.removeFirst(updated.count - Self.maxPromptHistoryEntries)
        }
        promptHistory = updated
    }

    /// Steps through `promptHistory` relative to the caller's `cursor`:
    /// - `movingDelta < 0` (e.g. `-1` for Up arrow): recalls older prompts, saving `currentDraft`
    ///   into `savedDraft` when first entering history from `cursor == nil`.
    /// - `movingDelta > 0` (e.g. `+1` for Down arrow): steps toward newer prompts, restoring
    ///   `savedDraft` and resetting `cursor = nil` once moving past the newest entry.
    /// Returns `nil` when no navigation change occurs (e.g. empty history or boundary reached).
    public func historyEntry(
        movingDelta: Int,
        currentDraft: String,
        cursor: inout Int?,
        savedDraft: inout String?
    ) -> String? {
        guard movingDelta != 0, !promptHistory.isEmpty else { return nil }

        if movingDelta < 0 {
            if let currentIndex = cursor {
                let clampedCurrent = min(max(currentIndex, 0), promptHistory.count - 1)
                guard clampedCurrent > 0 else { return nil }
                let nextIndex = max(0, clampedCurrent + movingDelta)
                cursor = nextIndex
                return promptHistory[nextIndex]
            } else {
                savedDraft = currentDraft
                let nextIndex = max(0, promptHistory.count + movingDelta)
                cursor = nextIndex
                return promptHistory[nextIndex]
            }
        } else {
            guard let currentIndex = cursor else { return nil }
            let clampedCurrent = min(max(currentIndex, 0), promptHistory.count - 1)
            let nextIndex = clampedCurrent + movingDelta
            if nextIndex >= promptHistory.count {
                cursor = nil
                let restored = savedDraft ?? ""
                savedDraft = nil
                return restored
            }
            cursor = nextIndex
            return promptHistory[nextIndex]
        }
    }

    nonisolated public static func draftKey(hostId: String?, agentId: String?) -> String {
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

    /// Maps a daemon wire `(hostId, wireScope)` pair (`"__draft__"` or `<agentId>`) to the canonical
    /// local `activeDraftKey` (`"draft::<hostId>"` or `"<hostId>::<agentId>"`).
    public static func localDraftKey(hostId: String, wireScope: String) -> String {
        let hid = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = wireScope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hid.isEmpty, !scope.isEmpty else { return "" }
        if scope == newSessionWireScope {
            return "draft::\(hid)"
        }
        return "\(hid)::\(scope)"
    }

    /// Maps a canonical local `draftKey` back to its daemon wire `(hostId, scopeKey, isNewSession)`.
    public static func wireTarget(forLocalDraftKey localKey: String) -> (hostId: String, scopeKey: String, isNewSession: Bool)? {
        let clean = localKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        if clean.hasPrefix("draft::") {
            let hid = String(clean.dropFirst("draft::".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hid.isEmpty else { return nil }
            return (hid, newSessionWireScope, true)
        }
        guard let sep = clean.range(of: "::") else { return nil }
        let hid = String(clean[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let aid = String(clean[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hid.isEmpty, !aid.isEmpty, !aid.hasPrefix("opt_") else { return nil }
        return (hid, aid, false)
    }

    public func isDraftFromRemote(forKey key: String) -> Bool {
        remoteOriginByKey[key] == true
    }

    public func cachedDraftText(forKey key: String) -> String {
        if activeDraftKey == key {
            return text
        }
        return draftsByKey[key]?.text ?? ""
    }

    public func cachedDraftRecord(forKey key: String) -> OrbitComposerDraftRecord? {
        if activeDraftKey == key {
            let record = currentRecord()
            return record.isEmpty ? nil : record
        }
        return draftsByKey[key]
    }

    public func cachedDraftKeys(forHostId hostId: String) -> [String] {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return [] }
        let agentPrefix = "\(cleanHost)::"
        let draftKey = "draft::\(cleanHost)"
        var keys = Set<String>()
        for key in draftsByKey.keys where key == draftKey || key.hasPrefix(agentPrefix) {
            keys.insert(key)
        }
        for key in nonEmptyDraftKeys where key == draftKey || key.hasPrefix(agentPrefix) {
            keys.insert(key)
        }
        if !activeDraftKey.isEmpty,
           (activeDraftKey == draftKey || activeDraftKey.hasPrefix(agentPrefix)),
           activeDraftIsNonEmpty || isDraftFromRemote(forKey: activeDraftKey) {
            keys.insert(activeDraftKey)
        }
        return Array(keys)
    }

    /// Applies an authoritative remote composer draft (or clear when `text.isEmpty`) from another
    /// device without triggering local edit echoes, while keeping SQLite synchronized so switching
    /// away and back never resurrects stale local text.
    public func applyRemoteDraft(
        forKey key: String,
        text nextText: String,
        isFromRemote: Bool,
        preserveDirective: Bool = true,
        sanitizedInlineMentionsJson: String? = nil,
        core: OrbitMobileCore? = nil,
        executor: OrbitCoreExecutor = .shared
    ) {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        let bounded = OrbitComposerDraftRecord.clampedUtf8(nextText, maxBytes: OrbitComposerDraftRecord.maxTextBytes)
        let nextRemote = isFromRemote && !bounded.isEmpty
        let existing = draftsByKey[normalized]
        let isActive = (activeDraftKey == normalized)
        let existingText = isActive ? text : (existing?.text ?? "")
        let existingRemote = remoteOriginByKey[normalized] ?? false

        // Short-circuit identical remote snapshots (e.g., on host reconnect) so we never burn
        // JSON encoding or SQLite writes when cached draft state is already in sync.
        if existingText == bounded
            && existingRemote == nextRemote
            && (bounded.isEmpty ? existing == nil : existing?.text == bounded) {
            return
        }

        bumpEditToken(forKey: normalized)
        if nextRemote {
            remoteOriginByKey[normalized] = true
        } else {
            remoteOriginByKey.removeValue(forKey: normalized)
        }

        let preservedMode = isActive ? deliveryMode : (existing?.deliveryMode ?? deliveryMode)
        let preservedDirective = preserveDirective
            ? (isActive ? slashDirectiveRaw : existing?.slashDirectiveRaw)
            : nil
        let preservedMentions = sanitizedInlineMentionsJson
            ?? (isActive ? inlineMentionsJson : existing?.inlineMentionsJson)
        let preservedPasted = isActive ? pastedAttachmentsJson : existing?.pastedAttachmentsJson
        let preservedQuotes = isActive ? diffQuotesJson : existing?.diffQuotesJson
        let preservedAttachments = isActive ? attachmentsJson : existing?.attachmentsJson
        let preservedSideQuestion = isActive ? sideQuestionDraft : existing?.sideQuestionDraft

        let nextRecord = OrbitComposerDraftRecord(
            text: bounded,
            deliveryMode: preservedMode,
            slashDirectiveRaw: preservedDirective,
            updatedAtMs: clockMs(),
            inlineMentionsJson: preservedMentions,
            pastedAttachmentsJson: preservedPasted,
            diffQuotesJson: preservedQuotes,
            attachmentsJson: preservedAttachments,
            sideQuestionDraft: preservedSideQuestion
        )
        saveInMemory(nextRecord, forKey: normalized)

        if isActive {
            persistTask?.cancel()
            persistTask = nil
            if text != bounded {
                applyLoadedFields(from: nextRecord, preserveGlobalDeliveryMode: true)
            }
        }

        if let core {
            enqueuePersistence(nextRecord, forKey: normalized, core: core, executor: executor)
        }
    }

    /// Updates `deliveryMode` from synced UI preferences without bumping local draft edit tokens.
    public func applyRemoteDeliveryMode(_ mode: OrbitComposerDeliveryMode) {
        guard deliveryMode != mode else { return }
        isApplyingLoadedState = true
        defer { isApplyingLoadedState = false }
        deliveryMode = mode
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
        let outgoingWasUnhydrated = !outgoingKey.isEmpty && outgoingKey == unhydratedScopeKey
        let outgoingSnapshot: OrbitComposerDraftRecord? = (outgoingKey.isEmpty || outgoingWasUnhydrated)
            ? nil
            : currentRecord()
        if let outgoingSnapshot {
            saveInMemory(outgoingSnapshot, forKey: outgoingKey)
        }
        if outgoingWasUnhydrated {
            unhydratedScopeKey = nil
        }
        persistTask?.cancel()
        persistTask = nil

        let now = clockMs()
        activeDraftKey = normalized
        if normalized.isEmpty {
            unhydratedScopeKey = nil
            applyEmptyLoadedFields(deliveryMode: deliveryMode)
        } else if let cached = draftsByKey[normalized] {
            if !cached.isExpired(nowMs: now) {
                unhydratedScopeKey = nil
                applyLoadedFields(from: cached, preserveGlobalDeliveryMode: true)
                // Still enqueue outgoing persistence so disk stays durable.
                if let core, let outgoingSnapshot {
                    enqueuePersistence(outgoingSnapshot, forKey: outgoingKey, core: core, executor: executor)
                }
                return
            }
            // Evict expired in-memory entry immediately so it never lingers in `draftsByKey` or
            // `nonEmptyDraftKeys` when `core == nil` or SQLite returns `nil`.
            draftsByKey.removeValue(forKey: normalized)
            remoteOriginByKey.removeValue(forKey: normalized)
            syncNonEmptyDraftKey(normalized, isNonEmpty: false)
            applyEmptyLoadedFields(deliveryMode: deliveryMode)
        } else {
            applyEmptyLoadedFields(deliveryMode: deliveryMode)
        }

        // 2. Enqueue outgoing persistence in strict per-key FIFO order.
        if let core, let outgoingSnapshot {
            enqueuePersistence(outgoingSnapshot, forKey: outgoingKey, core: core, executor: executor)
        }

        guard !normalized.isEmpty, let core else {
            unhydratedScopeKey = nil
            return
        }

        // 3. Hydrate uncached scope off the main thread, waiting for any prior SQLite op on this key
        //    and aborting if the user switched scope or started typing before hydration returned.
        unhydratedScopeKey = normalized
        let tokenAtLoadStart = editTokenByKey[normalized] ?? 0
        if let prior = lastPersistenceTaskByKey[normalized]?.task {
            await prior.value
        }
        guard activeDraftKey == normalized,
              (editTokenByKey[normalized] ?? 0) == tokenAtLoadStart else {
            return
        }

        guard let loadedResult: OrbitComposerDraftRecord? = await executor.runCancellable(lane: .localStore, {
            guard let loadedJson = try? core.getComposerDraft(draftKey: normalized),
                  let data = loadedJson.data(using: .utf8) else {
                return nil
            }
            return try? JSONDecoder().decode(OrbitComposerDraftRecord.self, from: data)
        }) else {
            return
        }
        guard activeDraftKey == normalized,
              (editTokenByKey[normalized] ?? 0) == tokenAtLoadStart else {
            return
        }
        if unhydratedScopeKey == normalized {
            unhydratedScopeKey = nil
        }
        guard !activeDraftIsNonEmpty else {
            return
        }
        guard let decoded = loadedResult else {
            draftsByKey.removeValue(forKey: normalized)
            remoteOriginByKey.removeValue(forKey: normalized)
            syncNonEmptyDraftKey(normalized, isNonEmpty: false)
            return
        }
        if decoded.isExpired(nowMs: clockMs()) {
            draftsByKey.removeValue(forKey: normalized)
            remoteOriginByKey.removeValue(forKey: normalized)
            syncNonEmptyDraftKey(normalized, isNonEmpty: false)
            enqueueDeletion(forKey: normalized, core: core, executor: executor)
            return
        }
        saveInMemory(decoded, forKey: normalized)
        applyLoadedFields(from: decoded, preserveGlobalDeliveryMode: true)
    }

    /// Schedules debounced SQLite persistence for the active draft off the main thread.
    public func schedulePersist(
        core: OrbitMobileCore,
        executor: OrbitCoreExecutor = .shared
    ) {
        let key = activeDraftKey
        guard !key.isEmpty, key != unhydratedScopeKey else { return }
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
            remoteOriginByKey.removeValue(forKey: normalized)
            draftsByKey.removeValue(forKey: normalized)
            syncNonEmptyDraftKey(normalized, isNonEmpty: false)
        }
        if activeDraftKey == normalized {
            applyEmptyLoadedFields(deliveryMode: deliveryMode)
            persistTask?.cancel()
            persistTask = nil
        }
        if let core, !normalized.isEmpty {
            enqueueDeletion(forKey: normalized, core: core, executor: executor)
        }
    }

    /// Restores a previously cleared draft record for `key` (e.g. after an optimistic submit RPC
    /// fails), updating live fields strictly when `key == activeDraftKey` and serializing durable
    /// SQLite persistence behind any prior delete/write for the same key.
    public func restoreDraft(
        forKey key: String,
        record: OrbitComposerDraftRecord,
        core: OrbitMobileCore? = nil,
        executor: OrbitCoreExecutor = .shared
    ) {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        bumpEditToken(forKey: normalized)
        remoteOriginByKey.removeValue(forKey: normalized)
        let bounded = OrbitComposerDraftRecord(
            version: record.version,
            text: record.text,
            deliveryMode: record.deliveryMode,
            slashDirectiveRaw: record.slashDirectiveRaw,
            updatedAtMs: clockMs(),
            inlineMentionsJson: record.inlineMentionsJson,
            pastedAttachmentsJson: record.pastedAttachmentsJson,
            diffQuotesJson: record.diffQuotesJson,
            attachmentsJson: record.attachmentsJson,
            sideQuestionDraft: record.sideQuestionDraft
        )
        saveInMemory(bounded, forKey: normalized)
        if activeDraftKey == normalized {
            persistTask?.cancel()
            persistTask = nil
            applyLoadedFields(from: bounded, preserveGlobalDeliveryMode: true)
            syncHasNonWhitespaceText()
            syncActiveNonEmptyDraftState()
        }
        if let core {
            if bounded.isEmpty {
                enqueueDeletion(forKey: normalized, core: core, executor: executor)
            } else {
                enqueuePersistence(bounded, forKey: normalized, core: core, executor: executor)
            }
        }
    }

    public func resetAll() {
        persistTask?.cancel()
        persistTask = nil
        unhydratedScopeKey = nil
        for (_, entry) in lastPersistenceTaskByKey {
            entry.task.cancel()
        }
        lastPersistenceTaskByKey.removeAll()
        draftsByKey.removeAll()
        remoteOriginByKey.removeAll()
        editTokenByKey.removeAll()
        if !nonEmptyDraftKeys.isEmpty {
            nonEmptyDraftKeys.removeAll()
        }
        if !promptHistory.isEmpty {
            promptHistory.removeAll()
        }
        activeDraftKey = ""
        applyEmptyLoadedFields(deliveryMode: .queue)
        if isAwaitingDecision { isAwaitingDecision = false }
    }

    private var activeDraftIsNonEmpty: Bool {
        hasNonWhitespaceText
            || !(slashDirectiveRaw?.isEmpty ?? true)
            || !OrbitComposerDraftRecord.isEmptyJsonPayload(inlineMentionsJson)
            || !OrbitComposerDraftRecord.isEmptyJsonPayload(pastedAttachmentsJson)
            || !OrbitComposerDraftRecord.isEmptyJsonPayload(diffQuotesJson)
            || !OrbitComposerDraftRecord.isEmptyJsonPayload(attachmentsJson)
            || !(sideQuestionDraft?.allSatisfy(\.isWhitespace) ?? true)
    }

    private func syncHasNonWhitespaceText() {
        let next = !text.allSatisfy(\.isWhitespace)
        if hasNonWhitespaceText != next {
            hasNonWhitespaceText = next
        }
    }

    private func syncActiveNonEmptyDraftState() {
        guard !activeDraftKey.isEmpty else { return }
        syncNonEmptyDraftKey(activeDraftKey, isNonEmpty: activeDraftIsNonEmpty)
    }

    private func syncNonEmptyDraftKey(_ key: String, isNonEmpty: Bool) {
        guard !key.isEmpty else { return }
        if isNonEmpty {
            if !nonEmptyDraftKeys.contains(key) {
                nonEmptyDraftKeys.insert(key)
            }
        } else if nonEmptyDraftKeys.contains(key) {
            nonEmptyDraftKeys.remove(key)
        }
    }

    private func bumpEditToken(forKey key: String) {
        if unhydratedScopeKey == key {
            unhydratedScopeKey = nil
        }
        editTokenByKey[key] = (editTokenByKey[key] ?? 0) &+ 1
        if editTokenByKey.count > Self.maxCachedScopes * 2 {
            let active = activeDraftKey
            let keep = Set(draftsByKey.keys)
            editTokenByKey = editTokenByKey.filter { $0.key == active || keep.contains($0.key) }
        }
    }

    private func currentRecord() -> OrbitComposerDraftRecord {
        OrbitComposerDraftRecord(
            text: text,
            deliveryMode: deliveryMode,
            slashDirectiveRaw: slashDirectiveRaw,
            updatedAtMs: clockMs(),
            inlineMentionsJson: inlineMentionsJson,
            pastedAttachmentsJson: pastedAttachmentsJson,
            diffQuotesJson: diffQuotesJson,
            attachmentsJson: attachmentsJson,
            sideQuestionDraft: sideQuestionDraft
        )
    }

    private func applyLoadedFields(
        from record: OrbitComposerDraftRecord,
        preserveGlobalDeliveryMode: Bool = false
    ) {
        isApplyingLoadedState = true
        defer { isApplyingLoadedState = false }
        if text != record.text { text = record.text }
        if !preserveGlobalDeliveryMode && deliveryMode != record.deliveryMode {
            deliveryMode = record.deliveryMode
        }
        if slashDirectiveRaw != record.slashDirectiveRaw { slashDirectiveRaw = record.slashDirectiveRaw }
        if inlineMentionsJson != record.inlineMentionsJson { inlineMentionsJson = record.inlineMentionsJson }
        if pastedAttachmentsJson != record.pastedAttachmentsJson { pastedAttachmentsJson = record.pastedAttachmentsJson }
        if diffQuotesJson != record.diffQuotesJson { diffQuotesJson = record.diffQuotesJson }
        if attachmentsJson != record.attachmentsJson { attachmentsJson = record.attachmentsJson }
        if sideQuestionDraft != record.sideQuestionDraft { sideQuestionDraft = record.sideQuestionDraft }
    }

    private func applyEmptyLoadedFields(deliveryMode nextMode: OrbitComposerDeliveryMode) {
        isApplyingLoadedState = true
        defer { isApplyingLoadedState = false }
        if !text.isEmpty { text = "" }
        if deliveryMode != nextMode { deliveryMode = nextMode }
        if slashDirectiveRaw != nil { slashDirectiveRaw = nil }
        if inlineMentionsJson != nil { inlineMentionsJson = nil }
        if pastedAttachmentsJson != nil { pastedAttachmentsJson = nil }
        if diffQuotesJson != nil { diffQuotesJson = nil }
        if attachmentsJson != nil { attachmentsJson = nil }
        if sideQuestionDraft != nil { sideQuestionDraft = nil }
    }

    private func saveInMemory(_ record: OrbitComposerDraftRecord, forKey key: String) {
        if record.isEmpty {
            draftsByKey.removeValue(forKey: key)
            remoteOriginByKey.removeValue(forKey: key)
            syncNonEmptyDraftKey(key, isNonEmpty: false)
            return
        }
        draftsByKey[key] = record
        syncNonEmptyDraftKey(key, isNonEmpty: true)
        if draftsByKey.count > Self.maxCachedScopes {
            let sorted = draftsByKey
                .filter { $0.key != activeDraftKey }
                .sorted { $0.value.updatedAtMs < $1.value.updatedAtMs }
            let overflow = draftsByKey.count - Self.maxCachedScopes
            for entry in sorted.prefix(overflow) {
                draftsByKey.removeValue(forKey: entry.key)
                remoteOriginByKey.removeValue(forKey: entry.key)
                editTokenByKey.removeValue(forKey: entry.key)
                // Intentionally keep `nonEmptyDraftKeys` intact on RAM LRU eviction because the
                // non-empty draft remains persisted in SQLite until cleared or emptied.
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
        persistenceTaskToken &+= 1
        let myToken = persistenceTaskToken
        let previous = lastPersistenceTaskByKey[key]?.task
        let next = Task { @MainActor [weak self] in
            if let previous { await previous.value }
            guard !Task.isCancelled else {
                if let self, self.lastPersistenceTaskByKey[key]?.token == myToken {
                    self.lastPersistenceTaskByKey.removeValue(forKey: key)
                }
                return
            }
            _ = await executor.runCancellable(lane: .localStore) {
                guard let encoded = try? JSONEncoder().encode(record),
                      let json = String(data: encoded, encoding: .utf8) else {
                    return
                }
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
            guard !Task.isCancelled else {
                if let self, self.lastPersistenceTaskByKey[key]?.token == myToken {
                    self.lastPersistenceTaskByKey.removeValue(forKey: key)
                }
                return
            }
            _ = await executor.runCancellable(lane: .localStore) {
                try? core.deleteComposerDraft(draftKey: key)
            }
            if let self, self.lastPersistenceTaskByKey[key]?.token == myToken {
                self.lastPersistenceTaskByKey.removeValue(forKey: key)
            }
        }
        lastPersistenceTaskByKey[key] = (myToken, next)
    }
}
