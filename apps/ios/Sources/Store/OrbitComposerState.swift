import Foundation
import SwiftUI

// MARK: - Single-Slot Composer Action & Delivery Behavior (H-22)

/// Single stationary circular right-hand action state in `OmniComposerView`,
/// matching HarmonyOS `resolveHarmonyComposerRightAction` and Desktop `resolveComposerActionMode` 1:1.
public enum OrbitComposerRightAction: Equatable, Sendable {
    case voiceStop
    case stop
    case sendBusy
    case sendIdle
    case voiceIdle

    public static func resolve(
        isVoiceRecording: Bool,
        isAgentBusy: Bool,
        canSend: Bool
    ) -> OrbitComposerRightAction {
        if isVoiceRecording {
            return .voiceStop
        }
        if isAgentBusy {
            return canSend ? .sendBusy : .stop
        }
        return canSend ? .sendIdle : .voiceIdle
    }
}

/// Active-turn prompt delivery behavior selected via short tap or 300ms long-press delivery menu.
/// Aligned across all four Orbit clients to `queue | steer` only (abort uses the explicit Stop action).
public enum OrbitComposerDeliveryBehavior: String, CaseIterable, Identifiable, Equatable, Sendable {
    case queue
    case steer

    public var id: String { rawValue }

    /// Normalizes persisted/synced string values; legacy `"interrupt"` gracefully degrades to `.queue`.
    public static func fromStorage(_ raw: String?) -> OrbitComposerDeliveryBehavior {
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

    public static func fromFfi(_ ffi: FfiActiveTurnSendBehavior) -> OrbitComposerDeliveryBehavior {
        switch ffi {
        case .queue: return .queue
        case .steer: return .steer
        }
    }

    /// Forces `.queue` whenever the agent is blocked on a pending permission or clarifying question
    /// so follow-ups never bypass an approval gate.
    public static func resolveEffective(
        requested: OrbitComposerDeliveryBehavior,
        isAwaitingDecision: Bool
    ) -> OrbitComposerDeliveryBehavior {
        isAwaitingDecision ? .queue : requested
    }
}

// MARK: - Fast Mode Capability Gate (H-27)

/// Desktop & HarmonyOS parity gate for Fast Mode visibility:
/// unconditionally hides Fast Mode for Antigravity / Gemini and providers that do not expose it,
/// and requires explicit `supportsFastMode == true` from the resolved selection or catalog spec.
public enum OrbitComposerFastModePolicy {
    public static func providerAllowsFastMode(_ provider: FfiProviderKind) -> Bool {
        switch provider {
        case .claudeCode, .codex:
            return true
        case .antigravity, .openCode, .geminiCli, .cursorAgent, .copilot,
             .goose, .pi, .kimi, .cline, .mistralVibe, .augment, .acp:
            return false
        }
    }

    public static func supportsFastMode(
        provider: FfiProviderKind,
        spec: FfiProviderModelSpec?,
        resolved: FfiResolvedModelSelection?
    ) -> Bool {
        guard providerAllowsFastMode(provider) else { return false }
        if let spec {
            return spec.supportsFastMode
        }
        if let resolved, resolved.provider == provider {
            return resolved.supportsFastMode
        }
        return false
    }
}

// MARK: - Local Scoped SQLite Draft Envelope (H-24)

/// Compact JSON envelope persisted to Rust SQLite via `get_composer_draft` / `set_composer_draft` / `delete_composer_draft`.
/// Scoped strictly by `${hostId}::${agentId}` (active sessions) or `draft::${hostId}` (new session drafts)
/// with 30-day TTL pruning on load and 64 KB UTF-8 text budget.
public struct OrbitPersistedSqliteDraftEnvelope: Codable, Equatable, Sendable {
    public static let currentVersion: Int = 1
    public static let debounceNanoseconds: UInt64 = 350_000_000
    public static let ttlMs: Int64 = 30 * 24 * 60 * 60 * 1000
    public static let maxTextBytes: Int = 64 * 1024

    public let version: Int
    public let text: String
    public let slashDirectiveRaw: String?
    public let updatedAtMs: Int64

    public init(
        version: Int = Self.currentVersion,
        text: String,
        slashDirectiveRaw: String? = nil,
        updatedAtMs: Int64 = Self.currentTimestampMs()
    ) {
        self.version = version
        self.text = Self.truncateUtf8(text, maxBytes: Self.maxTextBytes)
        let trimmedDir = slashDirectiveRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.slashDirectiveRaw = (trimmedDir?.isEmpty == false) ? trimmedDir : nil
        self.updatedAtMs = updatedAtMs
    }

    public var isEmpty: Bool {
        text.isEmpty && slashDirectiveRaw == nil
    }

    public func isExpired(nowMs: Int64 = Self.currentTimestampMs()) -> Bool {
        guard updatedAtMs > 0 else { return true }
        return (nowMs - updatedAtMs) > Self.ttlMs
    }

    public static func currentTimestampMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    public static func scopeKey(hostId: String?, agentId: String?) -> String? {
        let cleanHost = (hostId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return nil }
        let cleanAgent = (agentId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanAgent.isEmpty {
            return "\(cleanHost)::\(cleanAgent)"
        }
        return "draft::\(cleanHost)"
    }

    public static func truncateUtf8(_ string: String, maxBytes: Int) -> String {
        guard maxBytes > 0, !string.isEmpty else { return "" }
        if string.utf8.count <= maxBytes {
            return string
        }
        var byteCount = 0
        var endIdx = string.startIndex
        for idx in string.indices {
            let charBytes = String(string[idx]).utf8.count
            if byteCount + charBytes > maxBytes {
                break
            }
            byteCount += charBytes
            endIdx = string.index(after: idx)
        }
        return String(string[..<endIdx])
    }
}

// MARK: - Isolated High-Frequency Composer State

/// Isolated high-frequency observable state for the active composer input & attachments.
/// Separating keystroke, cursor, focus/blur, and draft mutations from `OrbitIosStore`
/// prevents every keystroke or keyboard transition from invalidating the transcript stage,
/// fleet sidebar, and shell containers.
@MainActor
public final class OrbitComposerState: ObservableObject {
    @Published public var text: String = "" {
        didSet {
            if oldValue != text {
                if text.isEmpty && isAutocompleteActive { isAutocompleteActive = false }
                onDraftMutated?()
                handleLocalSqliteDraftMutation()
            }
        }
    }
    @Published public var slashDirective: OrbitSlashDirective? = nil {
        didSet {
            if oldValue != slashDirective {
                onDraftMutated?()
                handleLocalSqliteDraftMutation()
            }
        }
    }
    @Published public var attachedContexts: [ComposerContextItem] = [] {
        didSet {
            if oldValue != attachedContexts {
                onDraftMutated?()
            }
        }
    }
    @Published public var registeredInlineMentions: [InlineMentionRegistration] = []
    @Published public var quotedDiffSnippets: [QuotedDiffSnippet] = [] {
        didSet {
            if oldValue != quotedDiffSnippets {
                onDraftMutated?()
            }
        }
    }
    @Published public var focusNonce: Int = 0
    @Published public var blurNonce: Int = 0
    @Published public var busySubmitMode: OrbitBusySubmitMode = .queue {
        didSet {
            guard !isSyncingDeliveryMode else { return }
            isSyncingDeliveryMode = true
            defer { isSyncingDeliveryMode = false }
            let mapped: OrbitComposerDeliveryBehavior = (busySubmitMode == .steer) ? .steer : .queue
            if deliveryBehavior != mapped {
                deliveryBehavior = mapped
            }
        }
    }
    @Published public var deliveryBehavior: OrbitComposerDeliveryBehavior = .queue {
        didSet {
            guard !isSyncingDeliveryMode else { return }
            isSyncingDeliveryMode = true
            defer { isSyncingDeliveryMode = false }
            switch deliveryBehavior {
            case .queue:
                if busySubmitMode != .queue { busySubmitMode = .queue }
            case .steer:
                if busySubmitMode != .steer { busySubmitMode = .steer }
            }
        }
    }
    @Published public var dismissedGoalIds: [String] = []
    @Published public var isAutocompleteActive: Bool = false
    public var isFocused: Bool = false {
        didSet {
            if !isFocused && isAutocompleteActive { isAutocompleteActive = false }
        }
    }

    public static let defaultSendBehaviorDefaultsKey = "orbit.ios.defaultSendBehavior"

    var onDraftMutated: (() -> Void)?

    private var isSyncingDeliveryMode: Bool = false
    private var lastObservedDefaultSendBehaviorRaw: String? = nil
    private var defaultsObserver: NSObjectProtocol? = nil
    private weak var sqliteStore: OrbitIosStore?
    private var activeSqliteScopeKey: String? = nil
    private var sqliteMutationSequence: UInt64 = 0
    private var sqliteMutations: [String: (generation: UInt64, task: Task<Void, Never>)] = [:]

    private func enqueueSqliteMutation(store: OrbitIosStore, key: String, json: String?) {
        guard let core = store.core else { return }
        let previous = sqliteMutations[key]?.task
        sqliteMutationSequence &+= 1
        let generation = sqliteMutationSequence
        let task = Task { @MainActor [weak self, weak store] in
            await previous?.value
            guard let self, let store else { return }
            defer {
                if OrbitDraftMutationOrderLogic.isCurrent(
                    generation: generation, latestGeneration: self.sqliteMutations[key]?.generation
                ) {
                    self.sqliteMutations.removeValue(forKey: key)
                }
            }
            guard store.core === core else { return }
            do {
                if let json {
                    try await store.saveLocalComposerDraft(draftKey: key, draftJson: json)
                } else {
                    try await store.deleteLocalComposerDraft(draftKey: key)
                }
            } catch {
                if OrbitDraftMutationOrderLogic.isCurrent(
                    generation: generation, latestGeneration: self.sqliteMutations[key]?.generation
                ) {
                    self.lastPersistedSignatureByScope.removeValue(forKey: key)
                }
            }
        }
        sqliteMutations[key] = (generation, task)
    }

    private var isHydratingSqliteDraft: Bool = false
    private var sqliteHydrationEpoch: UInt64 = 0
    private var sqliteDebounceTask: Task<Void, Never>? = nil
    private var pendingSqliteSnapshot: (scopeKey: String, text: String, directiveRaw: String?)? = nil
    private var lastPersistedSignatureByScope: [String: String] = [:]

    public init() {
        hydrateDefaultDeliveryBehaviorFromDefaults()
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncDefaultDeliveryBehaviorFromDefaults()
            }
        }
    }

    deinit {
        sqliteDebounceTask?.cancel()
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    private func hydrateDefaultDeliveryBehaviorFromDefaults() {
        let raw = UserDefaults.standard.string(forKey: Self.defaultSendBehaviorDefaultsKey)
        lastObservedDefaultSendBehaviorRaw = raw
        guard let raw else {
            return
        }
        let saved = OrbitComposerDeliveryBehavior.fromStorage(raw)
        if saved.rawValue != raw {
            UserDefaults.standard.set(saved.rawValue, forKey: Self.defaultSendBehaviorDefaultsKey)
            lastObservedDefaultSendBehaviorRaw = saved.rawValue
        }
        isSyncingDeliveryMode = true
        defer { isSyncingDeliveryMode = false }
        deliveryBehavior = saved
        switch saved {
        case .queue:
            busySubmitMode = .queue
        case .steer:
            busySubmitMode = .steer
        }
    }

    public func syncDefaultDeliveryBehaviorFromDefaults() {
        let raw = UserDefaults.standard.string(forKey: Self.defaultSendBehaviorDefaultsKey)
        guard raw != lastObservedDefaultSendBehaviorRaw else { return }
        lastObservedDefaultSendBehaviorRaw = raw
        let next = OrbitComposerDeliveryBehavior.fromStorage(raw)
        if deliveryBehavior != next {
            deliveryBehavior = next
        }
    }

    public func requestFocus() {
        focusNonce &+= 1
    }

    public func requestBlur() {
        blurNonce &+= 1
    }

    public func dismissGoalInShelf(_ goalId: String) {
        let clean = goalId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        var updated = dismissedGoalIds.filter { $0 != clean }
        updated.append(clean)
        if updated.count > 64 {
            updated = Array(updated.suffix(64))
        }
        dismissedGoalIds = updated
        sqliteStore?.updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(dismissedGoalIdsAdd: [clean])
        )
    }

    // MARK: - Scoped SQLite Draft Persistence (350ms Debounce + 30-Day TTL, H-24)

    public func bindSqliteStore(_ store: OrbitIosStore) {
        self.sqliteStore = store
    }

    /// Activates the SQLite draft scope for `(hostId, agentId)`, flushing any unsaved debounced
    /// snapshot for the previous scope and hydrating from SQLite ONLY when the in-memory/remote
    /// draft is still empty (coexisting cleanly with PR #136 real-time cross-device draft sync).
    public func activateSqliteDraftScope(
        hostId: String?,
        agentId: String?,
        store: OrbitIosStore
    ) {
        self.sqliteStore = store
        let nextKey = OrbitPersistedSqliteDraftEnvelope.scopeKey(hostId: hostId, agentId: agentId)
        let scopeChanged = activeSqliteScopeKey != nextKey

        if scopeChanged {
            if isAutocompleteActive { isAutocompleteActive = false }
            sqliteDebounceTask?.cancel()
            sqliteDebounceTask = nil
            if let pending = pendingSqliteSnapshot, store.isCoreReady {
                pendingSqliteSnapshot = nil
                persistDraftSnapshotToSqlite(
                    store: store,
                    scopeKey: pending.scopeKey,
                    textSnapshot: pending.text,
                    directiveRaw: pending.directiveRaw
                )
            }
            activeSqliteScopeKey = nextKey
        }

        guard let targetKey = nextKey, store.isCoreReady else { return }

        // If in-memory state or PR #136 remote sync already populated text/directive, never clobber it.
        guard text.isEmpty && slashDirective == nil else {
            // Seed last-persisted signature on scope switch if already populated in memory,
            // or schedule save if it hasn't been written to SQLite yet.
            return
        }

        sqliteHydrationEpoch &+= 1
        let capturedEpoch = sqliteHydrationEpoch
        let capturedHostId = hostId
        let capturedAgentId = agentId

        Task { @MainActor [weak self, weak store] in
            guard let self, let store else { return }
            await self.sqliteMutations[targetKey]?.task.value
            guard self.sqliteHydrationEpoch == capturedEpoch else { return }
            let rawJson: String?
            do {
                rawJson = try await store.loadLocalComposerDraft(draftKey: targetKey)
            } catch {
                return
            }

            guard self.sqliteHydrationEpoch == capturedEpoch,
                  self.activeSqliteScopeKey == targetKey,
                  store.selectedHostId == capturedHostId,
                  store.selectedAgentId == capturedAgentId else {
                return
            }

            guard let rawJson, !rawJson.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.lastPersistedSignatureByScope.removeValue(forKey: targetKey)
                return
            }

            guard let data = rawJson.data(using: .utf8),
                  let envelope = try? JSONDecoder().decode(OrbitPersistedSqliteDraftEnvelope.self, from: data),
                  envelope.version == OrbitPersistedSqliteDraftEnvelope.currentVersion,
                  !envelope.isExpired(),
                  !envelope.isEmpty else {
                // Corrupt, empty, or expired (>30 days) — prune from SQLite immediately.
                self.lastPersistedSignatureByScope.removeValue(forKey: targetKey)
                self.enqueueSqliteMutation(store: store, key: targetKey, json: nil)
                return
            }

            // Re-check that neither user typing nor a remote sync/clear mutated the composer while loading.
            guard self.text.isEmpty && self.slashDirective == nil else { return }

            let hydratedDirective = envelope.slashDirectiveRaw.flatMap { OrbitSlashDirective(rawValue: $0) }
            self.lastPersistedSignatureByScope[targetKey] = Self.draftSignature(
                text: envelope.text,
                directiveRaw: hydratedDirective?.rawValue
            )

            self.isHydratingSqliteDraft = true
            defer { self.isHydratingSqliteDraft = false }
            if !envelope.text.isEmpty {
                self.text = envelope.text
            }
            if let hydratedDirective {
                self.slashDirective = hydratedDirective
            }
        }
    }

    /// Immediately persists or deletes the active SQLite draft (called on disappear or app background).
    public func flushSqliteDraftNow(store: OrbitIosStore? = nil) {
        let resolvedStore = store ?? sqliteStore
        sqliteDebounceTask?.cancel()
        sqliteDebounceTask = nil
        guard let resolvedStore, resolvedStore.isCoreReady else { return }
        if let pending = pendingSqliteSnapshot {
            pendingSqliteSnapshot = nil
            persistDraftSnapshotToSqlite(
                store: resolvedStore,
                scopeKey: pending.scopeKey,
                textSnapshot: pending.text,
                directiveRaw: pending.directiveRaw
            )
            return
        }
        guard let key = activeSqliteScopeKey,
              key == OrbitPersistedSqliteDraftEnvelope.scopeKey(
                hostId: resolvedStore.selectedHostId,
                agentId: resolvedStore.selectedAgentId
              ) else {
            return
        }
        persistDraftSnapshotToSqlite(
            store: resolvedStore,
            scopeKey: key,
            textSnapshot: text,
            directiveRaw: slashDirective?.rawValue
        )
    }

    /// Immediately cancels any pending debounced write and deletes the active scope's SQLite draft.
    public func clearSqliteDraftNow(store: OrbitIosStore? = nil, hostId: String? = nil, agentId: String? = nil) {
        let resolvedStore = store ?? sqliteStore
        guard let resolvedStore, resolvedStore.isCoreReady else { return }
        let targetKey = OrbitPersistedSqliteDraftEnvelope.scopeKey(
            hostId: hostId ?? resolvedStore.selectedHostId,
            agentId: hostId == nil ? (agentId ?? resolvedStore.selectedAgentId) : agentId
        ) ?? activeSqliteScopeKey
        guard let targetKey else { return }
        if targetKey == activeSqliteScopeKey {
            if isAutocompleteActive { isAutocompleteActive = false }
            sqliteHydrationEpoch &+= 1
        }
        if pendingSqliteSnapshot?.scopeKey == targetKey {
            sqliteDebounceTask?.cancel()
            sqliteDebounceTask = nil
            pendingSqliteSnapshot = nil
        }
        lastPersistedSignatureByScope.removeValue(forKey: targetKey)
        enqueueSqliteMutation(store: resolvedStore, key: targetKey, json: nil)
    }

    private func handleLocalSqliteDraftMutation() {
        guard !isHydratingSqliteDraft else { return }
        guard let store = sqliteStore, store.isCoreReady else { return }
        guard let currentKey = OrbitPersistedSqliteDraftEnvelope.scopeKey(
            hostId: store.selectedHostId,
            agentId: store.selectedAgentId
        ) else {
            return
        }
        // CRITICAL: Ignore transient `composerState.text = ""` mutations fired synchronously
        // inside `OrbitIosStore.restoreComposerDraftForCurrentScope()` while switching scopes,
        // before `activateSqliteDraftScope` has flushed the prior scope and hydrated `currentKey`.
        guard activeSqliteScopeKey == currentKey else {
            return
        }

        sqliteHydrationEpoch &+= 1
        let textSnapshot = text
        let directiveRaw = slashDirective?.rawValue
        let isCleared = textSnapshot.isEmpty && directiveRaw == nil

        sqliteDebounceTask?.cancel()
        sqliteDebounceTask = nil

        if isCleared {
            // Delete immediately with zero debounce delay so PR #136 remote draft-clear sync
            // and local sends can NEVER race with a pending 350ms write and resurrect cleared text.
            pendingSqliteSnapshot = nil
            lastPersistedSignatureByScope.removeValue(forKey: currentKey)
            enqueueSqliteMutation(store: store, key: currentKey, json: nil)
            return
        }

        let signature = Self.draftSignature(text: textSnapshot, directiveRaw: directiveRaw)
        if lastPersistedSignatureByScope[currentKey] == signature {
            pendingSqliteSnapshot = nil
            return
        }

        pendingSqliteSnapshot = (scopeKey: currentKey, text: textSnapshot, directiveRaw: directiveRaw)

        sqliteDebounceTask = Task { @MainActor [weak self, weak store] in
            do {
                try await Task.sleep(nanoseconds: OrbitPersistedSqliteDraftEnvelope.debounceNanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, let store, store.isCoreReady else { return }
            guard let pending = self.pendingSqliteSnapshot, pending.scopeKey == currentKey else { return }
            self.pendingSqliteSnapshot = nil
            self.persistDraftSnapshotToSqlite(
                store: store,
                scopeKey: pending.scopeKey,
                textSnapshot: pending.text,
                directiveRaw: pending.directiveRaw
            )
        }
    }

    private func persistDraftSnapshotToSqlite(
        store: OrbitIosStore,
        scopeKey: String,
        textSnapshot: String,
        directiveRaw: String?
    ) {
        if textSnapshot.isEmpty && directiveRaw == nil {
            lastPersistedSignatureByScope.removeValue(forKey: scopeKey)
            enqueueSqliteMutation(store: store, key: scopeKey, json: nil)
            return
        }
        let signature = Self.draftSignature(text: textSnapshot, directiveRaw: directiveRaw)
        if lastPersistedSignatureByScope[scopeKey] == signature {
            return
        }
        let envelope = OrbitPersistedSqliteDraftEnvelope(
            text: textSnapshot,
            slashDirectiveRaw: directiveRaw
        )
        guard let data = try? JSONEncoder().encode(envelope),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        lastPersistedSignatureByScope[scopeKey] = signature
        enqueueSqliteMutation(store: store, key: scopeKey, json: json)
    }

    private static func draftSignature(text: String, directiveRaw: String?) -> String {
        "\(directiveRaw ?? "")\u{001F}\(text)"
    }
}

// MARK: - Composer Parity Store Helpers (Wave 1 / WS-IOS-3)

extension OrbitIosStore {
    /// True when queued prompts for the active session may safely be flushed/steered immediately.
    /// Strictly disabled while awaiting permission/question or on daemons lacking `supportsSafeQueueFlush`.
    public var canSafelyFlushActiveQueuedPrompts: Bool {
        if isActiveAgentAwaitingDecision {
            return false
        }
        if let host = activeHost, host.supportsServerQueue {
            return host.supportsSafeQueueFlush
        }
        return true
    }

    /// Strict Desktop/HarmonyOS parity gate for Fast Mode visibility on the active composer model.
    public var currentComposerSupportsFastMode: Bool {
        OrbitComposerFastModePolicy.supportsFastMode(
            provider: selectedProvider,
            spec: activeModelSpec,
            resolved: cachedResolvedModelSelection
        )
    }

    /// Dispatches the active composer draft with explicit `queue` / `steer` behavior.
    /// - Idle / new session / Personal Agent: uses `submitComposer()`.
    /// - Awaiting permission/question or `.queue`: safely enqueues via `enqueueComposerPrompt()`.
    /// - Busy + `.steer`: composes through core and sends via `sendPromptWithBehavior(...)`
    ///   with immediate local SQLite draft clear and lossless rollback on RPC failure.
    public func submitComposerWithDeliveryBehavior(_ requested: OrbitComposerDeliveryBehavior) {
        guard checkComposerAttachments(attachedContexts) else { return }
        guard let hid = selectedHostId else {
            presentSheetSafely(.qrPair)
            return
        }

        // New session draft, idle session, or Personal Agent chat -> standard submit flow.
        guard !isActiveAgentPersonalAgent,
              isActiveAgentTurnBusy,
              let aid = selectedAgentId,
              !aid.isEmpty else {
            submitComposer()
            return
        }

        let effectiveBehavior = OrbitComposerDeliveryBehavior.resolveEffective(
            requested: requested,
            isAwaitingDecision: isActiveAgentAwaitingDecision
        )

        if effectiveBehavior == .queue {
            enqueueComposerPrompt()
            return
        }

        // Active-turn `.steer` dispatch via Wave 0 `sendPromptWithBehavior`.
        let draftText = composerText
        let draftDirective = slashDirective
        let draftQuotes = quotedDiffSnippets
        let draftBaseContexts = attachedContexts
        let draftInlineMentions = registeredInlineMentions
        var mergedContexts = draftBaseContexts
        for reg in draftInlineMentions {
            guard OrbitComposerLogic.containsWholeToken(draftText, token: reg.token) else { continue }
            if !mergedContexts.contains(where: { $0.id == reg.item.id }) {
                mergedContexts.append(reg.item)
            }
        }
        guard checkComposerAttachments(mergedContexts) else { return }
        let hasText = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !mergedContexts.isEmpty || !draftQuotes.isEmpty || draftDirective != nil
        guard hasText || hasAttachments else { return }

        guard let core else {
            showToast(OrbitL10n.tr("Orbit core is not ready"), isWarning: true)
            return
        }

        let providerSnap = selectedProvider
        let cwdSnap = activeCwd
        let gitStagedSnap = gitStagedMode
        let gitRawDiffSnap = gitReview?.rawDiff
        let ffiInputs = Self.buildParityComposerInputs(
            contexts: mergedContexts,
            quotes: draftQuotes,
            gitStagedMode: gitStagedSnap,
            gitRawDiff: gitRawDiffSnap
        )

        // Clear draft immediately for responsive UI; retain full snapshot for lossless rollback on error.
        composerText = ""
        slashDirective = nil
        attachedContexts.removeAll()
        registeredInlineMentions.removeAll()
        quotedDiffSnippets.removeAll()
        composerState.clearSqliteDraftNow(store: self, hostId: hid, agentId: aid)
        hapticLight()

        let stableMessageId = "u_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"

        Task { @MainActor [weak self] in
            guard let self else { return }
            let composed: FfiComposedPrompt = await Task.detached(priority: .userInitiated) {
                core.composePrompt(
                    req: FfiComposePromptRequest(
                        provider: providerSnap,
                        rawText: draftText,
                        explicitDirective: draftDirective?.ffiValue,
                        hostId: hid,
                        cwd: cwdSnap,
                        contexts: ffiInputs.contexts,
                        quotes: ffiInputs.quotes,
                        pastes: ffiInputs.pastes
                    )
                )
            }.value

            guard !composed.isEmpty else { return }

            if composed.isBtw {
                let q = (composed.btwQuestion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                self.openSideQuestion(prefillAndSubmit: q.isEmpty ? nil : q)
                return
            }

            if composed.effectiveDirective == .plan, self.selectedMode != .plan {
                self.applySessionMode(.plan)
            }

            if composed.isCompact {
                let compactOutcome = await self.compactAgentContextScoped(hostId: hid, agentId: aid)
                switch compactOutcome {
                case .success:
                    self.hapticSuccess()
                    self.showToast(OrbitL10n.tr("Compacting context…"))
                    if self.selectedHostId == hid && self.selectedAgentId == aid {
                        self.reloadAgentStage(hostId: hid, agentId: aid)
                    }
                case .stale:
                    break
                case let .failure(msg):
                    self.restoreFailedBusyDraft(
                        hostId: hid,
                        agentId: aid,
                        text: draftText,
                        directive: draftDirective,
                        contexts: draftBaseContexts,
                        quotes: draftQuotes,
                        mentions: draftInlineMentions
                    )
                    self.hapticWarning()
                    self.showToast(msg, isWarning: true)
                }
                return
            }

            let outcome = await self.sendPromptWithBehavior(
                hostId: hid,
                agentId: aid,
                prompt: composed.wirePrompt,
                displayPrompt: composed.displayPrompt.isEmpty ? nil : composed.displayPrompt,
                badges: composed.badges,
                behavior: effectiveBehavior.ffiBehavior,
                messageId: stableMessageId
            )

            switch outcome {
            case .success:
                if self.selectedHostId == hid && self.selectedAgentId == aid {
                    self.reloadAgentStage(hostId: hid, agentId: aid)
                }
                self.showToast(OrbitL10n.tr("Steered active turn"))
            case .stale:
                break
            case let .failure(msg):
                self.restoreFailedBusyDraft(
                    hostId: hid,
                    agentId: aid,
                    text: draftText,
                    directive: draftDirective,
                    contexts: draftBaseContexts,
                    quotes: draftQuotes,
                    mentions: draftInlineMentions
                )
                self.hapticWarning()
                self.showToast(msg, isWarning: true)
            }
        }
    }

    /// Dispatches a queued prompt immediately while respecting `canSafelyFlushActiveQueuedPrompts`.
    public func steerOrSendQueuedPrompt(_ item: QueuedPromptItem) {
        guard canSafelyFlushActiveQueuedPrompts else {
            hapticWarning()
            return
        }
        guard let hid = selectedHostId, let aid = selectedAgentId else { return }
        let useServerQueue = activeHost?.supportsServerQueue == true
        if useServerQueue || !isActiveAgentTurnBusy {
            sendQueuedPromptNow(item)
            return
        }

        // Local-only queue while foreground running: remove from local tray and steer via `sendPromptWithBehavior`.
        removeQueuedPrompt(item)
        guard let core else { return }
        let providerSnap = selectedProvider
        let cwdSnap = activeCwd
        let ffiInputs = Self.buildParityComposerInputs(
            contexts: item.attachedContexts,
            quotes: item.quotedDiffSnippets,
            gitStagedMode: gitStagedMode,
            gitRawDiff: gitReview?.rawDiff
        )
        let messageId = "u_q_\(item.id)"

        Task { @MainActor [weak self] in
            guard let self else { return }
            let composed: FfiComposedPrompt = await Task.detached(priority: .userInitiated) {
                core.composePrompt(
                    req: FfiComposePromptRequest(
                        provider: providerSnap,
                        rawText: item.text,
                        explicitDirective: item.slashDirective?.ffiValue,
                        hostId: hid,
                        cwd: cwdSnap,
                        contexts: ffiInputs.contexts,
                        quotes: ffiInputs.quotes,
                        pastes: ffiInputs.pastes
                    )
                )
            }.value
            guard !composed.isEmpty else { return }
            let outcome = await self.sendPromptWithBehavior(
                hostId: hid,
                agentId: aid,
                prompt: composed.wirePrompt,
                displayPrompt: composed.displayPrompt.isEmpty ? nil : composed.displayPrompt,
                badges: composed.badges.isEmpty ? item.badges : composed.badges,
                behavior: .steer,
                messageId: messageId
            )
            switch outcome {
            case .success:
                if self.selectedHostId == hid && self.selectedAgentId == aid {
                    self.reloadAgentStage(hostId: hid, agentId: aid)
                }
            case .stale:
                break
            case let .failure(msg):
                self.hapticWarning()
                self.showToast(msg, isWarning: true)
            }
        }
    }

    private func restoreFailedBusyDraft(
        hostId: String,
        agentId: String,
        text: String,
        directive: OrbitSlashDirective?,
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet],
        mentions: [InlineMentionRegistration]
    ) {
        guard selectedHostId == hostId && selectedAgentId == agentId else { return }
        if !text.isEmpty {
            if composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                composerText = text
            } else {
                composerText = "\(text)\n\(composerText)"
            }
        }
        if slashDirective == nil, let directive {
            slashDirective = directive
        }
        for ctx in contexts where !attachedContexts.contains(where: { $0.id == ctx.id }) {
            attachedContexts.append(ctx)
        }
        for quote in quotes where !quotedDiffSnippets.contains(where: { $0.id == quote.id }) {
            quotedDiffSnippets.append(quote)
        }
        for mention in mentions where !registeredInlineMentions.contains(where: { $0.token == mention.token }) {
            registeredInlineMentions.append(mention)
        }
    }

    private static func buildParityComposerInputs(
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet],
        gitStagedMode: Bool,
        gitRawDiff: String?
    ) -> (
        contexts: [FfiComposerContextInput],
        quotes: [FfiComposerQuoteInput],
        pastes: [FfiComposerPasteInput]
    ) {
        var ffiContexts: [FfiComposerContextInput] = []
        var ffiPastes: [FfiComposerPasteInput] = []

        for ctx in contexts {
            switch ctx {
            case let .file(path):
                ffiContexts.append(.workspaceFile(path: path))
            case let .gitDiff(staged, label):
                let diffText: String? = (staged == gitStagedMode) ? gitRawDiff : nil
                ffiContexts.append(.gitDiff(staged: staged, label: label, diffText: diffText))
            case let .terminalOutput(label, content):
                ffiContexts.append(.terminalOutput(label: label, content: content))
            case let .assistantQuote(_, label, excerpt):
                ffiContexts.append(.assistantQuote(label: label, content: excerpt))
            case let .stagedImage(_, filename, remotePath, _, _, _):
                if let path = remotePath, !path.isEmpty {
                    ffiContexts.append(.image(path: path, filename: filename))
                }
            case let .stagedFile(_, filename, remotePath, _, _):
                if let path = remotePath, !path.isEmpty {
                    ffiContexts.append(.stagedFile(path: path, filename: filename))
                }
            case let .inlineFile(_, filename, content, _, _):
                ffiPastes.append(
                    FfiComposerPasteInput(
                        label: filename,
                        filename: filename,
                        content: content
                    )
                )
            }
        }

        let ffiQuotes = quotes.map { q in
            FfiComposerQuoteInput(
                path: q.path,
                lineNumber: q.lineNumber,
                code: q.content
            )
        }

        return (ffiContexts, ffiQuotes, ffiPastes)
    }
}
