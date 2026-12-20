import CryptoKit
import Foundation
import SwiftUI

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
                if !isHydratingSqliteDraft {
                    onDraftMutated?()
                    handleLocalSqliteDraftMutation()
                }
            }
        }
    }
    @Published public var slashDirective: OrbitSlashDirective? = nil {
        didSet {
            if oldValue != slashDirective {
                if !isHydratingSqliteDraft {
                    onDraftMutated?()
                    handleLocalSqliteDraftMutation()
                }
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
    @Published public var deliveryBehavior: OrbitComposerDeliveryBehavior = .queue
    public var busySubmitMode: OrbitBusySubmitMode {
        get { deliveryBehavior == .steer ? .steer : .queue }
        set {
            let mapped: OrbitComposerDeliveryBehavior = (newValue == .steer) ? .steer : .queue
            if deliveryBehavior != mapped {
                deliveryBehavior = mapped
            }
        }
    }
    @Published public var dismissedGoalIds: [String] = []
    public private(set) var undismissedGoalIds: Set<String> = []
    @Published public var enterToSend: Bool = true
    @Published public var isAutocompleteActive: Bool = false
    public var isFocused: Bool = false {
        didSet {
            if !isFocused && isAutocompleteActive { isAutocompleteActive = false }
        }
    }

    public static let defaultSendBehaviorDefaultsKey = "orbit.ios.defaultSendBehavior"
    public static let enterToSendDefaultsKey = "orbit.ios.enterToSend"
    public static let undismissedGoalIdsDefaultsKey = "orbit.ios.undismissedGoalIds"

    private struct DraftSignature: Equatable {
        let textByteCount: Int
        let textDigest: Data
        let directiveRaw: String?
        let isFromRemote: Bool

        init(text: String, directiveRaw: String?, isFromRemote: Bool) {
            let utf8 = Data(text.utf8)
            self.textByteCount = utf8.count
            self.textDigest = Data(SHA256.hash(data: utf8))
            self.directiveRaw = directiveRaw
            self.isFromRemote = isFromRemote
        }
    }

    private static let draftEncoder = JSONEncoder()
    private static let draftDecoder = JSONDecoder()

    var onDraftMutated: (() -> Void)?
    var onSqliteDraftHydrated: ((_ hostId: String?, _ agentId: String?, _ isFromRemote: Bool) -> Void)?
    public var isActiveDraftFromRemote: Bool = false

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
    private var sqliteHydrationTask: Task<Void, Never>? = nil
    private var sqliteDebounceTask: Task<Void, Never>? = nil
    private var pendingSqliteSnapshot: (scopeKey: String, text: String, directiveRaw: String?, isFromRemote: Bool)? = nil
    private var lastPersistedSignatureByScope: [String: DraftSignature] = [:]

    public init() {
        if UserDefaults.standard.object(forKey: Self.enterToSendDefaultsKey) != nil {
            enterToSend = UserDefaults.standard.bool(forKey: Self.enterToSendDefaultsKey)
        }
        if let savedUndismissed = UserDefaults.standard.stringArray(forKey: Self.undismissedGoalIdsDefaultsKey) {
            undismissedGoalIds = Set(savedUndismissed.filter { !$0.isEmpty }.suffix(64))
        }
        hydrateDefaultDeliveryBehaviorFromDefaults()
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncDefaultDeliveryBehaviorFromDefaults()
            }
        }
    }

    deinit {
        sqliteHydrationTask?.cancel()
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
        if deliveryBehavior != saved {
            deliveryBehavior = saved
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

    public func effectiveDeliveryBehavior(isAwaitingDecision: Bool) -> OrbitComposerDeliveryBehavior {
        OrbitComposerDeliveryBehavior.resolveEffective(
            requested: deliveryBehavior,
            isAwaitingDecision: isAwaitingDecision
        )
    }

    public func canSafelyFlushActiveQueuedPrompts(
        isAwaitingDecision: Bool,
        supportsServerQueue: Bool = false,
        supportsSafeQueueFlush: Bool = true
    ) -> Bool {
        if isAwaitingDecision {
            return false
        }
        if supportsServerQueue && !supportsSafeQueueFlush {
            return false
        }
        return true
    }

    public func setEnterToSend(_ enabled: Bool) {
        if enterToSend != enabled {
            enterToSend = enabled
        }
        UserDefaults.standard.set(enabled, forKey: Self.enterToSendDefaultsKey)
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
        if undismissedGoalIds.remove(clean) != nil {
            let sorted = Array(undismissedGoalIds).sorted()
            UserDefaults.standard.set(sorted, forKey: Self.undismissedGoalIdsDefaultsKey)
            sqliteStore?.pushCloudSyncPreferencesPatch(["undismissedGoalIds": sorted])
        }
        var updated = dismissedGoalIds.filter { $0 != clean }
        updated.append(clean)
        if updated.count > 64 {
            updated = Array(updated.suffix(64))
        }
        if dismissedGoalIds != updated {
            dismissedGoalIds = updated
        }
        sqliteStore?.updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(dismissedGoalIdsAdd: [clean])
        )
    }

    public func undismissGoalInShelf(_ goalId: String) {
        let clean = goalId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let removedLocal = dismissedGoalIds.contains(clean)
        if removedLocal {
            dismissedGoalIds.removeAll { $0 == clean }
        }
        let inserted = undismissedGoalIds.insert(clean).inserted
        if undismissedGoalIds.count > 64 {
            undismissedGoalIds = Set(Array(undismissedGoalIds).sorted().suffix(64))
        }
        if removedLocal || inserted {
            let sorted = Array(undismissedGoalIds).sorted()
            UserDefaults.standard.set(sorted, forKey: Self.undismissedGoalIdsDefaultsKey)
            sqliteStore?.pushCloudSyncPreferencesPatch(["undismissedGoalIds": sorted])
        }
    }

    func mergeSyncedUndismissedGoalIds(_ ids: [String]) {
        let cleaned = ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }
        var updated = undismissedGoalIds
        for gid in cleaned {
            updated.insert(gid)
        }
        if updated.count > 64 {
            updated = Set(Array(updated).sorted().suffix(64))
        }
        if updated != undismissedGoalIds {
            undismissedGoalIds = updated
            UserDefaults.standard.set(Array(updated).sorted(), forKey: Self.undismissedGoalIdsDefaultsKey)
        }
        let filteredDismissed = dismissedGoalIds.filter { !undismissedGoalIds.contains($0) }
        if filteredDismissed != dismissedGoalIds {
            dismissedGoalIds = filteredDismissed
        }
    }

    func resetForVaultClear() {
        sqliteHydrationEpoch &+= 1
        sqliteHydrationTask?.cancel()
        sqliteHydrationTask = nil
        sqliteDebounceTask?.cancel()
        sqliteDebounceTask = nil
        pendingSqliteSnapshot = nil
        activeSqliteScopeKey = nil
        lastPersistedSignatureByScope.removeAll()
        sqliteMutations.removeAll()
        isActiveDraftFromRemote = false
        if !text.isEmpty { text = "" }
        if slashDirective != nil { slashDirective = nil }
        if !attachedContexts.isEmpty { attachedContexts = [] }
        if !quotedDiffSnippets.isEmpty { quotedDiffSnippets = [] }
        if !registeredInlineMentions.isEmpty { registeredInlineMentions = [] }
        if !dismissedGoalIds.isEmpty { dismissedGoalIds = [] }
        if !undismissedGoalIds.isEmpty { undismissedGoalIds = [] }
        UserDefaults.standard.removeObject(forKey: Self.undismissedGoalIdsDefaultsKey)
    }

    // MARK: - Scoped SQLite Draft Persistence (350ms Debounce + 30-Day TTL, H-24)

    public func bindSqliteStore(_ store: OrbitIosStore) {
        self.sqliteStore = store
    }

    /// Persists a recovered draft snapshot for a background (non-active) session directly to SQLite
    /// without altering the currently active composer scope.
    func persistBackgroundDraftSnapshotToSqlite(
        store: OrbitIosStore,
        hostId: String,
        agentId: String,
        text: String,
        directiveRaw: String?
    ) {
        guard store.isCoreReady,
              let key = OrbitPersistedSqliteDraftEnvelope.scopeKey(
                hostId: hostId,
                agentId: agentId,
                draftWorkspaceId: nil,
                draftCwd: nil
              ) else {
            return
        }
        persistDraftSnapshotToSqlite(
            store: store,
            scopeKey: key,
            textSnapshot: text,
            directiveRaw: directiveRaw,
            isFromRemote: false
        )
    }

    /// Activates the SQLite draft scope for `(hostId, agentId, draftWorkspaceId, draftCwd)`, flushing any unsaved debounced
    /// snapshot for the previous scope and hydrating from SQLite ONLY when the in-memory/remote
    /// draft is still empty (coexisting cleanly with PR #136 real-time cross-device draft sync).
    public func activateSqliteDraftScope(
        hostId: String?,
        agentId: String?,
        draftWorkspaceId: String? = nil,
        draftCwd: String? = nil,
        store: OrbitIosStore
    ) {
        self.sqliteStore = store
        let isActiveSelectedHost = hostId == store.selectedHostId
        let resolvedWorkspaceId = draftWorkspaceId ?? (isActiveSelectedHost ? store.draftWorkspaceId : nil)
        let resolvedCwd = draftCwd ?? (isActiveSelectedHost ? store.activeCwd : nil)
        let nextKey = OrbitPersistedSqliteDraftEnvelope.scopeKey(
            hostId: hostId,
            agentId: agentId,
            draftWorkspaceId: resolvedWorkspaceId,
            draftCwd: resolvedCwd
        )
        let scopeChanged = activeSqliteScopeKey != nextKey

        if scopeChanged {
            if isAutocompleteActive { isAutocompleteActive = false }
            sqliteHydrationEpoch &+= 1
            sqliteHydrationTask?.cancel()
            sqliteHydrationTask = nil
            sqliteDebounceTask?.cancel()
            sqliteDebounceTask = nil
            if let pending = pendingSqliteSnapshot, store.isCoreReady {
                pendingSqliteSnapshot = nil
                persistDraftSnapshotToSqlite(
                    store: store,
                    scopeKey: pending.scopeKey,
                    textSnapshot: pending.text,
                    directiveRaw: pending.directiveRaw,
                    isFromRemote: pending.isFromRemote
                )
            }
            activeSqliteScopeKey = nextKey
        }

        guard let targetKey = nextKey, store.isCoreReady else { return }
        if !scopeChanged && sqliteHydrationTask != nil {
            return
        }

        // If in-memory state or PR #136 remote sync already populated text/directive, never clobber it.
        guard text.isEmpty && slashDirective == nil else {
            return
        }

        sqliteHydrationEpoch &+= 1
        sqliteHydrationTask?.cancel()
        let capturedEpoch = sqliteHydrationEpoch
        let capturedHostId = hostId
        let capturedAgentId = agentId

        sqliteHydrationTask = Task { @MainActor [weak self, weak store] in
            defer {
                if let self, self.sqliteHydrationEpoch == capturedEpoch {
                    self.sqliteHydrationTask = nil
                }
            }
            guard let self, let store, !Task.isCancelled else { return }
            await self.sqliteMutations[targetKey]?.task.value
            guard !Task.isCancelled, self.sqliteHydrationEpoch == capturedEpoch else { return }
            let rawJson: String?
            do {
                rawJson = try await store.loadLocalComposerDraft(draftKey: targetKey)
            } catch {
                return
            }

            let liveStoreKey = OrbitPersistedSqliteDraftEnvelope.scopeKey(
                hostId: store.selectedHostId,
                agentId: store.selectedAgentId,
                draftWorkspaceId: store.draftWorkspaceId,
                draftCwd: store.activeCwd
            )
            guard !Task.isCancelled,
                  self.sqliteHydrationEpoch == capturedEpoch,
                  self.activeSqliteScopeKey == targetKey,
                  liveStoreKey == targetKey,
                  store.selectedHostId == capturedHostId,
                  store.selectedAgentId == capturedAgentId else {
                return
            }

            guard let rawJson, !rawJson.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.lastPersistedSignatureByScope.removeValue(forKey: targetKey)
                return
            }

            guard let data = rawJson.data(using: .utf8),
                  let envelope = try? Self.draftDecoder.decode(OrbitPersistedSqliteDraftEnvelope.self, from: data),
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
            let hydratedFromRemote = envelope.isFromRemote ?? false
            self.lastPersistedSignatureByScope[targetKey] = DraftSignature(
                text: envelope.text,
                directiveRaw: hydratedDirective?.rawValue,
                isFromRemote: hydratedFromRemote
            )

            self.isHydratingSqliteDraft = true
            defer { self.isHydratingSqliteDraft = false }
            self.isActiveDraftFromRemote = hydratedFromRemote && !envelope.text.isEmpty
            if !envelope.text.isEmpty {
                self.text = envelope.text
            }
            if let hydratedDirective {
                self.slashDirective = hydratedDirective
            }
            self.onSqliteDraftHydrated?(capturedHostId, capturedAgentId, hydratedFromRemote)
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
                directiveRaw: pending.directiveRaw,
                isFromRemote: pending.isFromRemote
            )
            return
        }
        guard let key = activeSqliteScopeKey,
              key == OrbitPersistedSqliteDraftEnvelope.scopeKey(
                hostId: resolvedStore.selectedHostId,
                agentId: resolvedStore.selectedAgentId,
                draftWorkspaceId: resolvedStore.draftWorkspaceId,
                draftCwd: resolvedStore.activeCwd
              ) else {
            return
        }
        persistDraftSnapshotToSqlite(
            store: resolvedStore,
            scopeKey: key,
            textSnapshot: text,
            directiveRaw: slashDirective?.rawValue,
            isFromRemote: isActiveDraftFromRemote
        )
    }

    /// Immediately cancels any pending debounced write and deletes the active scope's SQLite draft.
    public func clearSqliteDraftNow(
        store: OrbitIosStore? = nil,
        hostId: String? = nil,
        agentId: String? = nil,
        draftWorkspaceId: String? = nil,
        draftCwd: String? = nil,
        explicitScopeKeys: [String] = []
    ) {
        let resolvedStore = store ?? sqliteStore
        guard let resolvedStore, resolvedStore.isCoreReady else { return }
        let resolvedHost = hostId ?? resolvedStore.selectedHostId
        let targetsActiveHost = resolvedHost == resolvedStore.selectedHostId
        let resolvedAgent = hostId == nil ? (agentId ?? resolvedStore.selectedAgentId) : agentId
        let resolvedWs = draftWorkspaceId ?? (targetsActiveHost && resolvedAgent == nil ? resolvedStore.draftWorkspaceId : nil)
        let resolvedCwd = draftCwd ?? (targetsActiveHost && resolvedAgent == nil ? resolvedStore.activeCwd : nil)
        var keysToClear: [String] = []
        if let primary = OrbitPersistedSqliteDraftEnvelope.scopeKey(
            hostId: resolvedHost,
            agentId: resolvedAgent,
            draftWorkspaceId: resolvedWs,
            draftCwd: resolvedCwd
        ) ?? activeSqliteScopeKey {
            keysToClear.append(primary)
        }
        if resolvedAgent == nil, let cleanHost = resolvedHost?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanHost.isEmpty {
            let legacyKey = "draft::\(cleanHost)"
            if !keysToClear.contains(legacyKey) {
                keysToClear.append(legacyKey)
            }
        }
        for extra in explicitScopeKeys where !extra.isEmpty && !keysToClear.contains(extra) {
            keysToClear.append(extra)
        }
        guard !keysToClear.isEmpty else { return }
        for targetKey in keysToClear {
            if targetKey == activeSqliteScopeKey {
                if isAutocompleteActive { isAutocompleteActive = false }
                sqliteHydrationEpoch &+= 1
                sqliteHydrationTask?.cancel()
                sqliteHydrationTask = nil
            }
            if pendingSqliteSnapshot?.scopeKey == targetKey {
                sqliteDebounceTask?.cancel()
                sqliteDebounceTask = nil
                pendingSqliteSnapshot = nil
            }
            lastPersistedSignatureByScope.removeValue(forKey: targetKey)
            enqueueSqliteMutation(store: resolvedStore, key: targetKey, json: nil)
        }
    }

    private func handleLocalSqliteDraftMutation() {
        guard !isHydratingSqliteDraft else { return }
        guard let store = sqliteStore, store.isCoreReady else { return }
        guard let currentKey = OrbitPersistedSqliteDraftEnvelope.scopeKey(
            hostId: store.selectedHostId,
            agentId: store.selectedAgentId,
            draftWorkspaceId: store.draftWorkspaceId,
            draftCwd: store.activeCwd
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
        sqliteHydrationTask?.cancel()
        sqliteHydrationTask = nil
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

        let fromRemoteSnapshot = isActiveDraftFromRemote
        let signature = DraftSignature(
            text: textSnapshot,
            directiveRaw: directiveRaw,
            isFromRemote: fromRemoteSnapshot
        )
        if lastPersistedSignatureByScope[currentKey] == signature {
            pendingSqliteSnapshot = nil
            return
        }

        pendingSqliteSnapshot = (
            scopeKey: currentKey,
            text: textSnapshot,
            directiveRaw: directiveRaw,
            isFromRemote: fromRemoteSnapshot
        )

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
                directiveRaw: pending.directiveRaw,
                isFromRemote: pending.isFromRemote
            )
        }
    }

    private func persistDraftSnapshotToSqlite(
        store: OrbitIosStore,
        scopeKey: String,
        textSnapshot: String,
        directiveRaw: String?,
        isFromRemote: Bool
    ) {
        if textSnapshot.isEmpty && directiveRaw == nil {
            lastPersistedSignatureByScope.removeValue(forKey: scopeKey)
            enqueueSqliteMutation(store: store, key: scopeKey, json: nil)
            return
        }
        let signature = DraftSignature(
            text: textSnapshot,
            directiveRaw: directiveRaw,
            isFromRemote: isFromRemote
        )
        if lastPersistedSignatureByScope[scopeKey] == signature {
            return
        }
        let envelope = OrbitPersistedSqliteDraftEnvelope(
            text: textSnapshot,
            slashDirectiveRaw: directiveRaw,
            isFromRemote: isFromRemote ? true : nil
        )
        guard let data = try? Self.draftEncoder.encode(envelope),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        lastPersistedSignatureByScope[scopeKey] = signature
        enqueueSqliteMutation(store: store, key: scopeKey, json: json)
    }
}
